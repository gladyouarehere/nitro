# Reverse-engineering mode (prototype)

**Status:** proof of concept on branch `feature/reverse-engineering`. The surface is a
separate view loop, not a rewrite of the editor; ordinary editing (`nitro run`, `nitro PATH`)
is unchanged.

**One sentence:** open an executable or shared library, browse its functions and linked
libraries, read targeted disassembly plus Ghidra C, select/copy text, rename
symbols/locals and type spellings, and let an external agent fetch either view or rename
things live over a JSON-lines socket.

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

- The sidebar has two clickable tabs, **Symbols** and **Strings** (Tab also flips between
  them while the sidebar owns focus). A search field sits below the tabs and owns typing by
  default, and again after any sidebar click; every printable keystroke then edits it with
  no separate focus step. It filters the active list case-insensitively as you type (symbol
  display/raw names, or string text). Clicking the assembly or C pane moves keyboard focus
  there, so plain letters never edit the filter behind the user's back; the unfocused field
  reads **click to filter**. Escape leaves the C pane first, then clears the filter, then
  returns to the project menu. A filtered symbol search covers every library export even
  when its library folder is collapsed.
- Application function symbols are listed in address order. Addresses never crowd the
  list; right-click a symbol or string to copy its relative or absolute address, each
  shown beside the action in the menu. Relative is the address minus the ELF image base
  (zero for PIE/shared objects, the first `PT_LOAD` address for non-PIE executables).
  Opening the function already shown (click, Enter or the agent's `goto`) leaves its
  assembly and C panes untouched instead of refetching them.
- The **Linked libraries (N)** group starts expanded as the final section of the scroll
  list — header followed by its libraries. Each library is itself a collapsible folder
  (`▸`/`▾`) and stays collapsed, so the default view adds only one row per library; its
  exported functions are leaves. Collapsing the group pins a **▸ Linked libraries (N)**
  row to the bottom edge, independent of how far the function list scrolls, with an
  `expand` hint on hover. This is the prototype's expansion of the existing collapsible
  tree idea rather than a second widget framework.
- **Strings** lists printable runs from `strings -a -n 4 -t x`. Their file offsets are
  mapped through the ELF section headers (`readelf -S -W`) to virtual addresses, so the
  copied address matches the disassembler; runs in non-loaded sections (debug data) are
  omitted because they have no runtime address. Strings are reference data: Enter keeps
  the row selected instead of disassembling, since objdump only decodes code sections.
- Symbols come from binutils:
  - `nm -S -n -C --defined-only` for the analysed file;
  - `objdump -d -C --no-show-raw-insn` function headers when nm has no symbols
    (stripped executable/object), plus direct `call` targets recovered as
    `sub_<address>` entries (indirect calls and local jumps are not treated as
    function entries);
  - `readelf -d` for NEEDED sonames and `ldconfig -p` to resolve them to paths, then
    `nm -D -S -n -C --defined-only` for each library's exported functions. The analysed
    binary is never executed (no `ldd`).
- All analysis runs on a worker thread. The frame thread only receives owned results.
  `max_symbols = 200,000`, `max_strings = 100,000`, `max_libraries = 64`, and
  `max_library_symbols = 4,000` bound a pathological input; a truncated view is reported
  by the counts, not silently pretended.

### Assembly pane

- Selecting a function requests a targeted objdump range on the analysis worker:
  `objdump -d -C -M intel --no-show-raw-insn --start-address=... --stop-address=...`.
  The requested span is the symbol extent plus 1 KiB on each side, so the pane can scroll
  into the preceding and following functions. No full instruction materialisation is
  retained, which keeps a large debug binary responsive and makes the same path work for a
  shared library.
- Instructions render in Intel/NASM-style syntax (Intel operand order, `[base+disp]`
  memory operands). Addresses and instruction text are drawn in the centre pane with three
  character cells of separation. Wheel, Home/End and the half-page chords
  (`M-,`/`M-.`) scroll it.
- The selected function's first and last instruction are marked with a 3 px accent rule —
  thicker than the header divider — and neighbour instructions are dimmed, so the function's
  beginning and end stay visible while scrolling above or below it.
- Clicking a function or library function in the sidebar jumps to its first instruction.
  Goto identifiers and `0x...` addresses are accepted by the agent CLI.

### Decompilation pane

- A Ghidra C pane sits beside the assembly. On landscape windows it is on the
  right; when the window is tiled tall/narrow (`width < height * 1.25`, or under
  980 drawable pixels) it moves underneath the assembly instead of shrinking
  both views to unusable columns.
- Backend: radare2 plus the **r2ghidra** plugin (`r2 -q -e bin.cache=true -c
  'e scr.color=0; aa; s ADDRESS; pdgj'`). This is the same C++ Ghidra
  decompiler engine, with its recovered signatures and types, not a
  pseudo-C reimplementation. The request runs on the existing analysis worker
  with a 120 s bound, so the frame loop stays responsive while Ghidra analyzes.
- C syntax is colored independently of the semantic annotations: keywords and
  control flow, built-in/types (`uint32_t`, `undefined4`, …), numeric literals,
  strings/chars and comments. Function/global/local/parameter spans keep their
  annotation colors, so highlighting survives every persisted rename.
- `pdgj` annotations map source spans to instruction/global addresses. Clicking a
  C line selects it and highlights every assembly line at those addresses with
  a soft blue tint (quieter than the selected row and function-bound rules);
  the tint follows the selection, not the pointer, so moving the mouse never
  changes the mapping. Wheel, Home/End and the half-page chords (`M-,`/`M-.`)
  scroll the pane under the pointer. Clicking a line focuses the C pane,
  selects the identifier under the pointer, and scrolls the assembly pane to
  the line's first instruction when that row is off screen. Clicking an
  assembly instruction moves the C cursor to the line it was decompiled from,
  scrolls that line into view, and marks every instruction belonging to that C
  line, so the two panes re-sync from either side. An instruction with no C line
  behind it (including when the function has no decompiled C) still tints itself
  alone and clears the C selection, so the click never does nothing.
- With the C pane focused, `x` looks up the selected identifier's cross
  references (`r2 axtj`, including calls and data references) and `d` jumps to
  its definition address. A single reference jumps immediately; several open
  the fuzzy picker (`references`) listing the caller and instruction for each
  hit. Accepting one jumps to the containing function and scrolls the assembly
  pane to the exact call/reference instruction. `x`/`d` are ignored while the
  sidebar owns typing, so they still filter symbol names there.
- Text is selectable in both panes: drag with the left button, press
  `Ctrl+C` to copy, and `Escape` to clear. Selection uses the rendered text
  (post-rename, post-type-substitution); assembly rows include the address
  column and its padding. Selection is document-relative, so scrolling does
  not move it.
- Identifier rendering and editing:
  - functions/globals resolve through the analysed symbols, so an existing
    sidebar rename immediately changes call sites and the function header;
  - data/global identifiers with no function-index entry get an address-keyed
    rename overlay;
  - locals and parameters get a function-address + original-name overlay;
  - type words (`undefined4`, `uint32_t`, `struct packet`, a lone typedef) get
    a project-wide spelling overlay applied to raw C segments only, never to
    strings, comments or annotated identifiers.
  Right-click an identifier for **Rename function / parameter / variable /
  symbol** (or `M-x` with a clicked token); right-click a type word for
  **Change type**. Either opens a small modal field with the old value fully
  selected; typing replaces it, Escape cancels, Enter applies. A type edit is
  accepted only when the text parses as a C type spelling (`const char *`,
  `unsigned long`, `struct foo *`, `uint8_t[16]`, a typedef name), and changing
  a displayed replacement updates the existing overlay instead of chaining it.
  All overlays are applied to the agent's `decompilation` output too.
- Installation: `sudo pacman -S r2ghidra` on Arch. A locally unpacked plugin
  also works by exporting `R2_LIBR_PLUGINS` and `SLEIGHHOME` (or
  `%SLEIGHHOME`) before launching `nitro re`; the worker inherits the launch
  environment. If neither is set, the worker auto-detects
  `$XDG_DATA_HOME/nitro/r2ghidra` (`~/.local/share/nitro/r2ghidra`) containing
  `libcore_r2ghidra.so` and `r2ghidra_sleigh/`. Missing r2/r2ghidra is reported
  in the pane and through `status.decompiler_error`, never as a blank pane.

### Call chains

- Press `c` in the assembly or C pane, or right-click and choose **Call chain**
  (also on sidebar function rows). The target is the call on the clicked
  instruction or C line (or the clicked function name), otherwise the function
  being read. A "Call chain for `name`?" dialog asks first, with **Yes**
  preselected: Enter/`y` opens, Esc/`n` cancels, ←/→/Tab/`h`/`l` choose. The
  menu item asks too.
- The view opens as a tab beside **Assembly** in the main area: `[Assembly]
  [↕ name ×]`. Several tabs can be open; an already open center is reused.
  Click a tab, press Tab (code panes) or `M-1` (Assembly) / `M-2`… to switch,
  and Ctrl+W or × to close. The C pane stays on the right as the preview.
- Time runs upward. The program's entry functions are at the bottom, callers
  fan out downward, the centered function D is marked (accent card, breathing
  halo, a soft band across its row), and callees grow above it. Callers are
  teal and callees amber. Each card shows the name, address and `↓callers
  ↑callees`; imports show their library.
- Each node's first call (in program order) stands straight above or below it,
  so the main story reads as one vertical column. One complete story is lit:
  an entry path into D (or into the selected caller), the selection, then first
  calls onward into the future. Pulses travel along it in the call direction,
  and the breadcrumb at the top spells it out (`_start › main › … › [D] › …`).
  Edges are rounded org-chart buses, so no edge cuts through a row of cards.
- Expansion rules: chains where each function has exactly one caller unroll by
  themselves up to 10 levels. D shows up to 8 callers and 8 callees; other
  branches show 4 while a per-side budget (36 callers, 40 callees, 3 levels of
  callees) lasts. Anything hidden is a `+N` badge on the card's outer edge:
  click it, or press Space on the card, to reveal it (all when ≤12, else 8 at a
  time). Space again folds a branch. A function already on its own path is
  drawn with a refresh mark and never expanded again, so recursion terminates.
- Navigation: drag or scroll to pan, Ctrl+wheel to zoom about the pointer,
  `=`/`-` to zoom, `f`/`0`/Home to frame everything. Arrows or `hjkl` walk to
  the nearest card in that direction (↑ is the future). The C pane previews the
  selection after a short pause (a click previews immediately) and lands on
  the call that leads up the lit story. Enter, double-click or **Open
  function** in the right-click menu makes it the function on screen as a
  recorded jump (C-o returns) and switches back to Assembly. `c` (or **Center
  here**) re-centers the tab on the selected card with a sliding transition.
  Esc returns to Assembly and restores the function that was on screen before
  the call view, unless a card was opened.
- Data: on the first request the worker runs one `objdump -d` over the whole
  analysed binary and builds the call graph in memory (`callgraph.zig`). Edges
  are direct `call`/`bl`, tail `jmp`/`b` to another function's entry, and
  GOT-indirect import calls (`call *[rip+x]  # <puts@GLIBC…>`). Every later
  query and expansion is a memory lookup. Imports are leaves named after the
  library export; their callers are known even though libraries are never
  disassembled. Indirect calls through registers and vtables have no static
  target and are not shown.
- Rendering stays inside the 16,384-quad frame batch: cards get their share
  first, edges fall back to square corners when the budget is short, and the
  dot grid draws only when there is room. Sidebar names emit only the glyphs
  the row can show.

### Revisit cache

- Navigating away from a function parks its disassembly and Ghidra C under
  `(address, library)`. The same bounded session cache serves `C-o`/`C-u`, `M-o`/`M-u`,
  sidebar and picker jumps, definition jumps and agent `goto`. A hit installs both panes
  synchronously: no radare2 process, no `aa`, and no pane-clearing flicker. `decompiling`
  is false on a hit, so `decompilation` polling returns the cached function immediately.
- The cache holds the last `max_cached_panes` (8) functions per pane and evicts the oldest.
  It is session-scoped and starts empty when a binary is reopened. Raw decompiler output is
  cached; persisted symbol/global/local renames are applied at render time, so cached panes
  always show current names. Cached disassembly is relabelled from the jump target, so a
  rename also updates the assembly header on return.
- Performance rule for this surface: anything an RE view would otherwise recompute on a
  return visit must be cached and reused, with a bounded size and an explicit key. New panes
  and queries follow this rule instead of adding another blocking call.

### Pane layout

- The sidebar's right edge and the C pane's assembly-side divider (left when the
  C pane is beside, top when it is below) are mouse-draggable. Hovering or
  dragging lights a 3px accent stripe; each split clamps to both panes'
  minimum extents.
- Pane sizes are stored in `~/.config/nitro/re/ui.json` (`0` means the automatic
  share), so a resize survives the next interactive launch. Scripted
  `--frames` runs keep the deterministic automatic layout.
- `PaneLayout` in `src/reverse/ui.zig` declares every pane as a
  `ui.split.Split`; a new pane (a strings view, a hex pane) is one field with
  its minimums and `resizable` flag plus its draw function. It must not add a
  second divider-drag implementation.

### Zoom

- `Ctrl+=` / `Ctrl+-` / `Ctrl+0` scale the whole surface (menu, sidebar, assembly,
  picker) on the same 1.125 cadence as the editor's pane zoom, clamped to 8–96 px.
  There is no pane tree here, so the editor's `_all` variants mean the same thing.
  Zoom is a scale change on exact outlines (`Font.setPixelHeight`), not an atlas
  rebake.
- The scale is global, not per directory: closing an interactive window writes
  `~/.config/nitro/re/ui.json`, and the next launch applies it over the
  `--font-px` base (default 16). `Ctrl+0` returns to that base. Scripted
  `--frames` runs neither read nor write it, so captures stay deterministic.

### Jump history

- `C-o` and `M-o` go back; `C-u` and `M-u` go forward. This surface assigns those existing
  editor chords a jump-list meaning; the editor's key table already emits
  `terminal_control 15/21` and `buffer_history_previous` / `run_last_shell_command`, which
  `jumpActionFor` maps here.
- A history entry stores raw symbol name, address and library index, so a later rename
  updates the label without breaking the jump target. Forward history is truncated by a
  new jump, like a browser or vim jumplist.
- Leaving a function records the decompiler line and clicked token on its entry, so
  `C-o`/`C-u` returns to the line you were reading (highlighted, with `x`/`d` still
  targeting that token) instead of the top of the function.
- A revisit is served from the pane cache keyed by `(address, library)`: back/forward
  restores the parked disassembly and C instead of re-running radare2 or Ghidra.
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
{"cmd":"decompile","symbol":"main"}
{"cmd":"decompilation"}
{"cmd":"assembly"}
{"cmd":"rename","symbol":"sub_401000","name":"inspect_packet"}
{"cmd":"rename","address":"0x405000","name":"global_state"}
{"cmd":"rename-variable","function":"main","variable":"value","name":"total"}
{"cmd":"rename-batch","renames":[{"symbol":"sub_401000","name":"parse"},{"address":"0x405000","name":"state"}]}
{"cmd":"callgraph","symbol":"parse_packet","up":10,"down":3,"open":true}
{"cmd":"view"}
```

- `status` → mode, project name/binary, `analyzing`, app symbol count, library count,
  current selected symbol, `decompiling`, `decompiled`, `decompiler_error`, and the
  agent `mirror` directory.
- `open` → resolves against the editor process' working directory; a missing project entry
  is created automatically.
- `symbols` → up to 200 application symbols first, then library exports; `name`, `raw`
  and `address` are included. Filter matches display or raw names. `libraries` lists each
  linked library, its resolved path, and how many exports were indexed.
- `goto` → name, raw name, plain versioned name (`printf` matches
  `printf@@GLIBC_2.2.5`), or an address/address inside a symbol's extent.
- `decompile` → with `symbol`, jumps there and queues Ghidra; without it uses
  the current selection. The reply includes the target and `decompiling`.
- `decompilation` → when ready, returns the whole rendered C function in
  `code` with every persisted rename applied. Poll it (or use the CLI wrapper),
  because decompilation is asynchronous.
- `assembly` (alias `disassembly`) → current targeted disassembly as
  `lines: [{address, text}]`.
- `rename` → names the matched symbol's address in its own image (aliases at that address
  follow; an equal raw name in another library or translation unit does not), redraws the
  sidebar immediately, relabels the assembly header if it is the current symbol, and
  persists the overlay. With `address` instead of `symbol`, names that main-binary
  address, symbol or decompiler-discovered global alike.
- `rename-variable` → stores a function-address-scoped local/parameter rename;
  the next `decompilation` reply and the window show the new name.
- `rename-batch` → many function/address renames in one step and one metadata
  write; `results` reports each entry. `ok` is true only when every entry applied.
- `callgraph` → the call tree the canvas would draw for that function (default:
  the selection), with every rename applied: `text` (indented, greppable; callers
  nest under what they call, callees under their caller, `… +N more` where a
  branch is cut) and `tree` (nested JSON with name, address, library, call `site`,
  `cycle`, `more`). `up`/`down` set the depths. While the graph is first built
  the reply is `{"ok":true,"building":true}`; poll again. `open: true` also
  opens the tab for the human, with no confirmation.
- `view` → what the human sees: active `tab`, all `tabs`, the `function` on
  screen, the C cursor line (`c_line`, `c_line_text`), and, on a call tab, the
  same `text`/`tree` as `callgraph` for the tab as displayed (expansions and
  selection included).

### CLI wrappers

```sh
nitro re projects
nitro re open ./target
nitro re status
nitro re symbols packet
nitro re goto sub_401000
nitro re decompile sub_401000
nitro re disassembly sub_401000
nitro re rename sub_401000 inspect_packet
printf 'sub_401000 parse\n0x405000 state\n' | nitro re rename-batch
nitro re callgraph parse_packet --up 10 --down 3 --open | jq -r .text
nitro re view | jq -r .calls.text
nitro re rename-var main value total
nitro re ctl '{"cmd":"status"}'
```

`decompile` and `disassembly` poll the window until the worker finishes and
print one complete JSON document, so an agent needs no timing logic. A sample
hand-in-hand loop:

```sh
nitro re decompile parse_packet | jq -r .code
nitro re rename-var parse_packet value packet_len
nitro re rename parse_packet parse_header_v2
nitro re decompile parse_header_v2
```

All command output is JSON on **stdout** (usage/help is the one text exception), so an
agent can pipe it directly. `projects` works without a running window; the rest require
one and report `no running reverse-engineering window` otherwise.

Safe rename example for an agent:

```sh
nitro re status
nitro re symbols parse
nitro re rename parse parse_header_v2
nitro re goto parse_header_v2
```

The user sees the sidebar label change and the assembly pane navigate without restarting or
saving/reloading the binary.

### Agent mirror

The open project is also a folder of plain files, kept in step with the window, at
`${XDG_CONFIG_HOME:-~/.config}/nitro/re/mirror/<binary>-<hash>/` (`status.mirror`
names it):

|File|Contents|
|---|---|
|`README.md`|What the files are and the commands that drive the window|
|`functions.tsv`|address, size, name, original name, caller count, callee count|
|`names.tsv`|`0xADDRESS<TAB>name` for every function — editable|
|`callgraph.txt`|every function with what it calls and who calls it (once the graph is built)|
|`view.txt`|the screen in words: tab, function, C line, the call tree shown|
|`c/0x<address>.c`|Ghidra C of each function decompiled this session, with current names (`c/<library>-0x….c` for library functions)|

Editing a name in `names.tsv` and saving renames that function live: the worker
checks the file's size/mtime twice a second, and the frame thread applies only lines
whose name differs from the current one. After any rename (window, CLI or file) the
mirror is rewritten, so the files always show current names. For about 1.5 s after a
rename the window ignores reads of the old file, so an in-flight read cannot undo it;
an edit saved in that window can be overwritten. Use `rename-batch` when an agent
needs an atomic, acknowledged rename. Writes go through the same coalescing atomic
writer as project metadata.

## Persistence

- Two files hold the same overlays:
  - the config registry at `.../nitro/re/projects/<sha256>.json`, keyed by SHA-256 of the
    absolute binary path (`NITRO_RE_CONFIG` overrides the `re` root; tests use a temp
    registry);
  - a hidden project file beside the binary, `.<binary-basename>.nitro-re.json`
    (`.tool.nitro-re.json` for `tool`). It carries no absolute path, so a repository or
    archive can be handed to someone else and keep its names. The registry loads first,
    then the local file overrides it key by key.
- The project menu reads only each registry file's `version`/`name`/`binary`; overlays
  are parsed when a project opens. All load/serialisation code lives in
  `src/reverse/projects.zig` (`load`, `Snapshot`); the UI only decides when to save.
- Contents (metadata version 3): display name, absolute binary path (registry only), and
  the overlay lists. Keys are what makes each overlay stable:

  |List|Key|Meaning|
  |---|---|---|
  |`addresses`|library basename (absent = main binary) + image-relative address|every function and global name|
  |`variables`|library + function address + original decompiler name|local/parameter names|
  |`types`|original emitted spelling|project-wide type spelling|
  |`renames`|raw symbol name|version 1/2 only; see below|

  Entries are sorted before encoding for stable diffs. A file is capped at 64 MiB.
- Migration: versions 1 and 2 named functions by raw name in **every** image. They load
  into a legacy table that is resolved when analysis lands — each symbol with that raw
  name gets its own `addresses` entry (an existing address name wins), exactly the names
  the old version displayed. Raw names that match nothing in the current binary are kept
  and written back under `renames`, so a changed binary loses nothing. Older Nitro builds
  refuse version 3 files instead of silently dropping their names.
- Symbol, string and decompiler data are always re-derived on open; a changed executable
  cannot be shown through a stale parse. Address keys follow the binary: rebuilding it
  moves functions, as it already did for local/parameter names.
- A file that exists but cannot be read (syntax error, merge conflict markers, over the
  cap) is reported in the status line and log and is **never overwritten** for that
  session; the other file keeps saving.
- Writes run on a dedicated writer task beside the analysis worker (atomic temp + fsync +
  rename), never on the frame thread, and never queue behind a running r2/Ghidra request.
  Pending bytes are coalesced per path, so a burst of agent renames writes only the newest
  state. Shutdown waits for the writer to drain, so a rename followed by an immediate
  close is not lost. A new project's registry entry is written at open; the local file is
  written only when at least one overlay exists, so merely opening a system binary does
  not create files next to it. A read-only binary directory falls back to the registry
  alone; asynchronous disk failures show a status error and log the failing path.
- No instruction edits, comments, undo history, jump history or raw Ghidra text are
  persisted. Type changes are display overlays, not r2ghidra type-database edits.

## Architecture / files

|File|Role|
|---|---|
|`src/reverse/model.zig`|Owned symbol/library/assembly model, nm/objdump/readelf parsers, renames, jump history|
|`src/reverse/analysis.zig`|Worker thread: binutils capture, nm/objdump header fallback, per-symbol disassembly, r2 decompilation and cross references; separate coalescing metadata writer|
|`src/reverse/projects.zig`|XDG project registry, overlay load/serialisation (`load`, `Snapshot`), atomic metadata write, socket path|
|`src/reverse/control.zig`|Unix socket accept loop, SPSC command/reply handoff, blocking CLI client|
|`src/reverse/ui.zig`|Project menu, mouse+keyboard picker, symbol sidebar, assembly pane, jump keys, control dispatch|
|`src/reverse/cli.zig`|`nitro re` window options, CLI wrappers, project listing|
|`src/reverse/callgraph.zig`|Whole-image call graph from `objdump -d`: branch parser, compressed caller/callee adjacency|
|`src/reverse/callview.zig`|Call-chain canvas: expansion budgets, spine layout, springs, camera, hit tests, drawing, agent text/JSON|
|`src/reverse/mirror.zig`|Agent mirror file formats and the `names.tsv` edit parser|
|`src/reverse/root.zig`|Test aggregator and public imports|
|`src/reverse/test_support.zig`|Fixture discovery, bounded tool capture, env isolation|
|`src/reverse/fixture_tests.zig`|Real-ELF protection/stripping/exports assertions|
|`src/reverse/testdata/`|C/C++ fixture sources compiled by `tools/reverse/build-fixtures.sh`|

The view runs on the reusable program layer: `framework/app.zig` owns the window,
renderer, analytic font, per-frame arena, batcher and pacing; `platform/sdl.zig`
emits generic `Window`/`Event`s; `editor/input.zig` translates those events so the
RE surface keeps the editor's C-o/C-u/M-o/M-u and M-q semantics. It also reuses
`editor/picker.zig` (picker model, fuzzy ranking, background `FileScan`),
`core/spsc.zig`, and the bundled/default font path. `nitro re` is therefore the
second program on the framework after `nitro demo`.

The RE surface lays its panes out with `ui/split.zig` splits, not the editor's
`panes.PaneTree`. That is deliberate: adding new pane payload kinds would touch the
17k-line editor runner and its session schema for a two-pane screen. Every RE pane
declares its split constraints (minimums, automatic share, `resizable`) in one place, so
mouse resizing is a property of the pane rather than a copy of the editor's divider
gesture. The next merge can promote these splits to pane-tree leaves once the
interaction set is stable.

## Limits and next steps

- **Decompiler scope.** Each function request spawns one `r2` process and runs `aa`
  before `pdgj`; large binaries pay that analysis cost per jump. The pane is read-only
  apart from rename and type-spelling overlays — there is no struct layout editor,
  aggregate-field editor or comment editor yet. Local renames and type changes are display
  overlays (function address + original name for locals/parameters, emitted spelling for
  types), so they survive reanalysis but do not rewrite r2's variable or type metadata.
  Address/global renames affect the C pane; objdump operand text is not rewritten with
  variable names. If r2ghidra is missing, the pane and `decompiler_error` say so instead of
  falling back to misleading pseudo-C.
- **Cross references are radare2 `axtj` results; the call graph is direct calls only.**
  `x` resolves the identifier's address and lists callers/data references with the
  instruction each one came from; several hit the picker, a single hit jumps straight
  there. The call-chain view covers direct, tail and GOT-indirect calls in the analysed
  binary; calls through registers or vtables are invisible, a library is not analysed
  internally, and `objdump` output above 256 MiB is refused. There is no
  per-instruction xref column and no data/section/type browser.
- **No pinch zoom.** The vendored SDL 3.2 has no pinch events; zoom with Ctrl+wheel or
  `=`/`-`.
- **Stripped recovery is a call-target heuristic:** it can include PLT stubs or miss leaf
  functions, and it is not a full function-boundary analysis.
- **No relocations/base address adjustment.** libc symbols show their link-time addresses;
  ASLR slide is not applied to labels.
- **Stripped library fallback is limited.** `nm -D` is the library path; a library with no
  dynamic function symbols appears as an empty folder.
- **Function extents are heuristics** for objdump-only binaries (next header, or 0x400 for
  the last). nm sizes are used when present.
- **No true NASM printer.** binutils has no NASM dialect; `-M intel` gives Intel operand
  order and bracketed memory operands, but keeps GAS spellings such as `DWORD PTR [rax]`.
  ndisasm cannot map virtual addresses or symbols without a separate ELF lookup.
- **No rename/type undo.** Rename or change the type again, or edit either overlay JSON
  (symbols are re-derived; address keys in the overlay are authoritative).
- **No idle-frame fingerprint.** The surface presents at roughly 60 Hz while open. Input
  arrives immediately through SDL's wake path, but an untouched window still burns frames.
- **Single default socket.** Use `--control PATH`/`NITRO_RE_SOCKET` for isolated instances.
- **No analysis cancellation.** A worker tool call is bounded at 30 seconds, but closing the
  window waits for an in-flight analysis request to finish.
- **No automatic reopen of the last project.** The menu is the default page; this is a
  deliberate prototype choice, not session restoration.

## Test fixtures and protection coverage

`zig build test` builds real C/C++ fixture binaries before running the suite:

```sh
tools/reverse/build-fixtures.sh "$(command -v zig)" .zig-cache/re-fixtures
```

The source is in `src/reverse/testdata/`. The generated set includes:

- `demo_debug`: PIE, `-fstack-protector-all`, `-D_FORTIFY_SOURCE=2`,
  `-fcf-protection=full`, RELRO + BIND_NOW, NX stack, C constructors, local/static
  functions, hidden and exported symbols, function-pointer dispatch and `libm`.
- `demo_stripped`: the same program with no `.symtab`, exercising call-target
  `sub_` recovery.
- `demo_partial`: symbols retained, debug info stripped.
- `demo_nopie`: non-PIE `EXEC` with absolute addresses.
- `libfixture.so` / `libfixture_stripped.so`: shared library with exported and
  hidden symbols; the stripped copy must expose only dynamic exports.
- `demo_linked`: linked against `libfixture.so` via `$ORIGIN`; exercises sibling
  library resolution instead of relying on `ldconfig`.
- `demo_cpp` / `demo_cpp_stripped`: namespaces, virtual methods, overloads and
  template instantiations, with and without `.symtab`.

The tests assert the protection properties with `readelf`/`objdump`, verify the
constructor marker file is **not** created during analysis (proving the target is
not executed), parse the unstripped/stripped/C++/non-PIE/shared/linked variants,
exercise targeted disassembly bounds and determinism, and analyse the real
`/usr/bin/ls` stripped executable as a system-binary check. Session-level tests
drive real fixture analysis, live `open`/`status`/`symbols`/`libraries`/`goto`/
`rename` control JSON, persisted rename metadata, jump history and picker state.

## Verification performed

```sh
# unit tests: 806 pass, 2 environment/platform skips
zig build test -Dsystem-install=false --summary all

# real Vulkan window; the worker auto-detects ~/.local/share/nitro/r2ghidra
./zig-out/bin/nitro re --project .zig-cache/re-fixtures/demo_debug \
  --frames 320 --capture /tmp/re-decomp.png --capture-frame 300 --window 1280x800
# exit 0: right-hand Ghidra C pane, indented library rows, "main decompiled"

# live agent path while the window is running
./zig-out/bin/nitro re status
./zig-out/bin/nitro re decompile main      # returns complete rendered C JSON
./zig-out/bin/nitro re disassembly main    # returns instruction JSON
./zig-out/bin/nitro re rename-var main value total
./zig-out/bin/nitro re decompile main      # code now declares "uint32_t total;"
./zig-out/bin/nitro re rename main main_agent
./zig-out/bin/nitro re decompile main_agent # signature shows "bool main_agent(...)"
```

The captured frames confirm: project menu and existing-project row; symbol list with
addresses; indented linked-libraries children; assembly header/instructions; libc
disassembly with a `libc` tag; and the Ghidra C pane with recovered types at 1280x800.
Session tests cover hover source-address extraction, C-pane variable rename, address
rename persistence, the landscape/portrait split decision, right-click menu contents,
type-spelling validation and substitution, selection highlight emission through the frame
batcher, and a `.tool.nitro-re.json` write/reload round trip on a copied binary.
