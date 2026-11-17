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
  display/raw names, or string text). Keyboard focus follows the pointer: the pane under it
  (sidebar, assembly or call canvas, C) owns keys such as typing, `h`, `H`, `t`, `c`, and
  carries a 2px blue outline. Clicking is not needed, so letters reach the filter only
  while the pointer is over the sidebar; elsewhere the field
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
  exported functions are leaves. Collapsing a group hides only its children: its
  header stays in the same scroll list, never pinned to the bottom. Disclosure
  controls (including library folders) do not receive content-selection styling;
  only symbol and string rows do.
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
- Word highlights (Ghidra/Binary Ninja style): rest the pointer on a word —
  register, constant, identifier, address — in either pane for 350 ms and every
  whole-word occurrence on the visible lines of both panes gets a quiet grey
  background until the pointer leaves it. With the assembly or C pane focused,
  `h` marks the hovered word (else the last clicked one) permanently in the
  next color that function does not use yet (six slots: amber, green, pink,
  cyan, violet, orange); `h` on a marked word removes it, and `H` (Shift+h)
  removes the function's marks on words the focused pane shows (a symbol both
  panes show is one mark, so it leaves both). The clicked occurrence gets a faint
  box with a blue underline, so it is clear which word `h` acts on when the
  pointer is not resting on another word. Marks are scoped to
  one function: `value` marked in `foo` stays plain in `bar`, and the assembly
  context lines of neighbouring functions are never marked (`h` there reports
  it). Marks match the rendered text, so a later rename of the word leaves the
  old mark behind (shortcut: no rename-follow).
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

### Value traces

A trace follows one piece of data through the binary instead of the call
structure: which functions it reaches, how it gets there, and which of them read
or write it. It opens as a `↝ name` tab in the same canvas as call chains.

- **Start one** with `t` in the assembly or C pane (or right-click → **Trace
  data / parameter / return value / constant / variable**; sidebar rows too). A "Trace
  name?" dialog asks first, like the call chain, and the trace already runs
  while it is shown. What `t` traces depends on the token:

  |Under the cursor|Seed|
  |---|---|
  |C global, assembly `# addr <name>` operand, sidebar string|the data at that address (`memory`); a symbol start widens to the whole symbol|
  |C parameter|that parameter of the function on screen (`param`, slot = C position)|
  |call / C function name / sidebar function|its return value, into every caller (`result`); imports work by name|
  |C or assembly constant|every instruction using that immediate (`constant`)|
  |C local variable|its value at the assignment that reaches the clicked occurrence: that occurrence when it is assigned (`x = …`, `x += …`), else the nearest assignment above, else the first below (`local`). The seed is the last register/stack-defining instruction on that C line's addresses, followed forward and backward. A local never assigned in C (an array whose address is passed) has nothing to trace|

- **Reading it.** Below the seed is where the data **comes from**, above it is
  where it **flows to**; the two sides are separate edge sets, so a function
  feeding the seed never shows up as a destination. Each card's detail row says
  how the data crosses its edge — `arg2`, `ret`, `reads`, `writes`, `uses`,
  `via g_name` — and right-aligned chips say what the function does with it:
  **R** reads it, **W** writes it, **!** it stops there (reaches an indirect
  call, or is stored to memory the pass cannot name). No chip means it only
  passes the data on. For data seeds R/W are loads/stores of that memory
  (directly or through a pointer to it); for value seeds R means the value is
  used in a computation, compare or dereference and W means it is stored outside
  the stack frame. A **dashed** edge means the data only got there through a
  pointer dereference the pass cannot name precisely.
- Navigation, previews, Enter, `c` (re-center), `+N` badges and cycle marks
  are the call-chain ones. The C preview lands on the function's first
  instruction that touches the data.
- **Engine** (`dataflow.zig`): the whole-image Intel `objdump` pass is kept on
  the worker (shared with the call graph), and a trace decodes only the
  functions it reaches. Per function: basic blocks, a machine pass that
  resolves stack slots (relative to the entry stack pointer, through `rbp`
  frames and pushes) and constant addresses (`lea reg,[rip+x]` then
  `[reg+8]`), then a flow-sensitive taint fixpoint over registers, stack slots
  and globals. Calls use the SysV x86-64 convention (integer arguments, stack
  arguments, `xmm0-7`); a call passes only what the callee actually reads, or
  for imports the argument registers set up before it. Data enters callees as
  parameters and comes back through `rax` only to callers that passed it in;
  data a function returns regardless of its input (a getter) reaches every
  caller. Stores to a global hand the data to every function that loads it.
  A backward pass over the same instructions answers "comes from":
  parameters lead to callers' arguments, `rax` after a call to the callee's
  returns, loads of a global to its writers. Import returns are modelled as
  derived from their arguments (weak). Fixture traces run in milliseconds after
  the first objdump; `max_analyses = 50,000` and `max_edges = 200,000` bound a
  pathological binary and mark the result truncated.

#### Open challenges

These are known gaps, in rough order of how often they will mislead; each says
what goes wrong today.

1. **Pointer aliasing / heap objects.** Memory through an unknown pointer is not
   tracked: storing the value into `*p` marks the function `!` (escape) and the
   trail ends; loading through a pointer the pass did not derive from the seed
   yields nothing. Fix: points-to sets per allocation site (Andersen-style) or at
   least field-sensitive tracking of objects reached from parameters.
2. **Out-parameters.** `init(&local)` writing traced data into the caller's
   stack slot is invisible; so is `memcpy(dst, traced, n)` making `dst` traced
   (imports are only "return derived from arguments"). Fix: per-function
   mod/ref summaries for pointer parameters, plus a small model table for libc
   copy/format functions.
3. **Indirect calls and vtables.** `call rax` / `call [rax+0x18]` stop the
   trace (`!` chip). Fix: resolve function-pointer tables in `.data`/`.rodata`,
   C++ vtables via RTTI/typeinfo, and record observed targets.
4. **Argument detection is a heuristic.** A call's arguments are the
   registers set up in its own block (as a SysV prefix) or passed through
   unwritten; arguments prepared in an earlier block are missed for imports,
   and the linear scan is not path-sensitive. Internal callees use the
   parameters they read, which is reliable. Fix: per-path liveness, and arities
   from DWARF/demangled C++ signatures/libc prototypes.
5. **Context-insensitive.** A callee receives the union of what all callers
   passed; a parameter-derived return goes back only to callers that passed
   traced data, but a helper called from many places (e.g. `strlen` wrappers)
   still merges contexts. Fix: k-limited call strings or IFDS-style summaries.
6. **Float parameters from C.** A C parameter maps to its C position as an
   integer slot; a `double` parameter really lives in `xmm`. Fix: read the
   decompiled signature's types (or DWARF) to place float arguments.
7. **ABI and architecture.** SysV x86-64 ELF only (`value traces support
   x86-64 binaries only` otherwise). Windows x64 (rcx, rdx, r8, r9 + shadow
   space) and AArch64 (x0-x7) need their own register tables and an objdump
   operand parser each.
8. **Locals as seeds.** Ghidra does not expose a local's storage through
   `pdgj`, so a C local cannot be a seed yet (globals, parameters, returns and
   constants can). Fix: query r2's variable storage (`afvj`) for the function.
9. **Library internals.** Libraries are never disassembled; a trace enters an
   import and stops there. Fix: load each NEEDED library's objdump on demand
   and continue into exported functions.
10. **Huge binaries.** The objdump text (up to 256 MiB) stays in worker memory
    for the session, and the trace is recomputed per seed (results are cached
    per seed, 8 at a time). Fix: stream-parse into a compact decoded form and
    cache per-function summaries across traces.
11. **Whole-symbol granularity for globals.** Accesses to `g+8` and `g+16` are
    the same object unless the seed is an exact address without a symbol;
    struct fields of globals are merged. Fix: field ranges from DWARF/types.
12. **Runtime confirmation.** Static edges are possibilities; a debugger
    session (ptrace + hardware watchpoints on the seed) could mark edges that
    actually happen and turn dashed edges solid.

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
- Word marks join the same timeline: `C-o` first undoes the `h`/`H` changes made at the
  current history entry (newest first, colors restored), then jumps back; `C-u` redoes
  them before jumping forward. A new jump drops undone mark changes, like forward history.
- **Rule for new features:** every operation where undo makes sense (marks, renames,
  type changes, layout/tab changes and the like) joins this timeline, so `C-o`/`M-o`
  undo it and `C-u`/`M-u` redo it, following the `MarkEdit` pattern in `ui.zig`.
  Pure navigation stays as plain jumps; read-only actions (copy, previews) are not
  recorded.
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
{"cmd":"trace","symbol":"g_config","depth":6,"open":true}
{"cmd":"trace","symbol":"parse_packet","arg":1}
{"cmd":"trace","symbol":"malloc","ret":true}
{"cmd":"trace","const":"0x4e49"}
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
- `trace` → a value trace as `text` (indented: `comes from` / `flows to`, each
  line with `[RW]`, `edge=arg2`, `site=0x…`, `stops:…`) and `tree` (nested JSON:
  `comes_from` / `flows_to` arrays with `name`, `address`, `access` (`r`, `w`,
  `rw`, `""`), `edge`, `weak`, `stops`, `site`, `cycle`, `more`, plus
  `analyzed`/`truncated`). Seeds: `symbol` or `address` alone traces data (a
  function name is rejected: pass `arg` N, 1-based, or `ret`), `const` a number.
  `depth` (default 6) limits both sides. Replies `building: true` until the
  worker answers; a failed trace is reported once and retried on the next
  request. `open: true` also opens the tab.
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
nitro re trace g_config --open | jq -r .text        # data: who reads/writes it, where it goes
nitro re trace parse_packet --arg 1 | jq '.tree.flows_to'
nitro re trace malloc --ret | jq -r .text            # where an allocation goes
nitro re trace 0x4e49 --const | jq -r .text          # every use of a magic number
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
  |`highlights`|library + function address + displayed word|`h` word mark and its palette slot (`color`, 0–5)|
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
|`src/reverse/analysis.zig`|Worker thread: binutils capture, nm/objdump header fallback, per-symbol disassembly, r2 decompilation and cross references, the shared whole-image `dataflow.Program` for call graphs and traces; separate coalescing metadata writer|
|`src/reverse/projects.zig`|XDG project registry, overlay load/serialisation (`load`, `Snapshot`), atomic metadata write, socket path|
|`src/reverse/control.zig`|Unix socket accept loop, SPSC command/reply handoff, blocking CLI client|
|`src/reverse/ui.zig`|Project menu, mouse+keyboard picker, symbol sidebar, assembly pane, jump keys, control dispatch|
|`src/reverse/cli.zig`|`nitro re` window options, CLI wrappers, project listing|
|`src/reverse/callgraph.zig`|Whole-image call graph from `objdump -d`: branch parser, compressed caller/callee adjacency (`fromDirected` also builds trace graphs)|
|`src/reverse/dataflow.zig`|Value traces: Intel operand decoder, basic blocks, stack/constant-address machine pass, call arity, forward/backward taint, flow graph with R/W access|
|`src/reverse/callview.zig`|Call-chain and value-trace canvas: expansion budgets, spine layout, springs, camera, hit tests, R/W chips, dashed weak edges, agent text/JSON|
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
