	# nitro — Agent Handbook

**nitro** is a Linux-first, GPU-owned, AI-native code editor: Zig + SDL3 (window/input/IME) + raw Vulkan on Linux / D3D12 on Windows.
Mission: make Cursor look like software from 20 years ago. Fluid streaming AI edits, <5ms p99 input-to-photon,
every layer owned by us. Full context: **GOAL.md** (what to build, why, decisions), **PROGRESS.md** (what exists).

The window, renderer, text and UI stack is also a reusable program layer (`src/framework/`): new tools,
viewers, simulations and games use it instead of forking the editor loop. See **§Program layer** below.

## Documents — where to find what

| File          | Purpose                                                                              |
|---------------|--------------------------------------------------------------------------------------|
| `GOAL.md`     | Vision, performance contract, core decisions, phased roadmap. Goals marked `[x]` when done. |
| `PROGRESS.md` | Living log: everything done/changed/deleted, newest first. Append-only.               |
| `AGENTS.md`   | This file. Entry point + workflow rules.                                              |
| `EXTENDING.md`| User-facing extension API: settings, commands, keys, events, languages.               |
| `DEPENDENCIES.md` | Host packages, toolchain pin, linker notes, and per-platform build requirements.  |
| `REVERSE_ENGINEERING.md` | Prototype RE surface, project/menu model, symbol and assembly view, jump keys, live agent socket and CLI. Rule: every RE operation where undo makes sense must be undone by C-o/M-o and redone by C-u/M-u (§Jump history). |
| `src/framework/root.zig` | Reusable program API (`Window`, `Renderer`, `Batcher`, `Font`, `App`). See §Program layer. |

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
10. **Commit and push every completed work session.** After verification, commit the session's
    project changes and push every resulting commit to its configured upstream branch. Never
    leave a completed commit only in the local repository. If a push fails, record the local
    commit hash and exact blocker in `PROGRESS.md` and tell the user; retry when the blocker clears.
11. **Merge completed worktree branches into `main`/`master`.** After verifying and committing
    work in a worktree, merge its branch into the repository's primary branch (`main`, or
    `master` when that is the primary branch), verify the combined result, and push the primary
    branch to its configured upstream. A pushed worktree branch alone is not completion.
    Preserve unrelated user changes; never reset, discard, or overwrite them to make a merge
    succeed. Resolve integration conflicts without dropping either change; if safe integration
    is blocked, record the exact blocker in `PROGRESS.md` and tell the user.

## Commands

> Agents: keep this section current. `zig build` is the source of truth once Phase 0 lands.

Provision a fresh Arch/CachyOS machine (idempotent; `--check` reports without installing):

```sh
./install_arch_dependencies.sh              # editor build prerequisites + auto-detected GPU ICD; no language tools
./install_arch_dependencies.sh --check      # report prerequisite state only
./install_arch_dependencies.sh --with-zig   # also install pinned zig 0.17.0 (sha256-verified tarball)
./install_arch_dependencies.sh --with-ime   # also install fcitx5, for IME/CJK verification (risk #9)
# --with-lsp and --with-languages remain accepted as compatibility no-ops;
# language support installs on first open after one Yes/No/Never prompt
```

Provision Fedora x86_64 using the existing Zig 0.17.0 on PATH:

```sh
./install_fedora_dependencies.sh           # DNF editor prerequisites; never installs Zig or language tools
./install_fedora_dependencies.sh --check   # report only; no installs or downloads
./install_fedora_dependencies.sh --yes     # accept DNF's install prompt
./install_fedora_dependencies.sh --with-ime # also install fcitx5 and GTK/Qt integrations
./install_fedora_dependencies.sh --no-driver # retain the existing Vulkan driver packages
```

Run the Fedora script as your normal user; only the DNF step uses sudo.
It includes Mesa Vulkan drivers and retains an existing proprietary NVIDIA
installation. Proprietary NVIDIA kernel setup remains distribution-specific:
use the [RPM Fusion NVIDIA instructions](https://rpmfusion.org/Howto/NVIDIA)
when needed. Language support is checked on the first file of a language and
installed only after the user accepts; nothing is downloaded during setup.

Provision Debian x86_64 using the existing Zig 0.17.0 on PATH:

```sh
./install_debian_dependencies.sh           # APT editor prerequisites; never installs Zig or language tools
./install_debian_dependencies.sh --check   # report only; no installs or downloads
./install_debian_dependencies.sh --yes     # accept APT's install prompt
./install_debian_dependencies.sh --with-ime # also install fcitx5 and GTK/Qt integrations
./install_debian_dependencies.sh --no-driver # retain the existing Vulkan driver packages
```

Run the Debian script as your normal user; only the APT step uses sudo.
It includes Mesa Vulkan drivers and retains an existing proprietary NVIDIA
installation. Language support (servers, grammars, Ruff/Pyright, evaluator
runtimes) is checked on the first file of a language and installed only after
the user accepts. Debian's missing `ruff` no longer matters at setup time: the
Python prompt installs Ruff (with Pyright) on demand.

```sh
zig build                        # local editor + sidecar; native Linux also installs to /usr/local (sudo if needed)
zig build -Doptimize=fast # release; same native Linux system installation
zig build -Dsystem-install=false # local artifacts only
./tools/install-system.sh ./zig-out/bin/nitro ./zig-out/bin/sidecar ~/.local # install latest build for this user without sudo
zig build --prefix /tmp/nitro-stage # custom prefixes disable automatic system installation
zig build test-install           # installer + terminal lifecycle checks (Python 3, disposable prefixes; no sudo)
zig build test                   # unit tests + real C/C++ RE fixture binaries (use --summary all)
tools/reverse/build-fixtures.sh "$(command -v zig)" .zig-cache/re-fixtures # rebuild fixtures manually
nitro                                           # branch default: detached reverse-engineering project menu
nitro run                                       # detached editor; returns immediately
nitro re                                        # same reverse-engineering project menu
nitro re --project PATH                         # open a binary in the RE surface
nitro re projects|status|symbols [FILTER]|goto SYMBOL|open PATH|ctl JSON
                                                # JSON-lines control of the running RE window (live updates)
nitro re decompile [SYMBOL]                     # complete Ghidra C via r2ghidra (right or bottom pane)
                                                #   revisits reuse a bounded (address, library) pane cache
                                                #   cache anything reusable: no repeat r2/Ghidra work
nitro re disassembly [SYMBOL]                   # live targeted Intel disassembly JSON
nitro re rename SYMBOL NAME | rename-var SYMBOL OLD NEW
                                                # symbol/address and C local/parameter renames persist
nitro re rename-batch < pairs.txt               # many renames, one step: stdin lines "OLD NEW" (OLD = name or 0xADDR)
nitro re callgraph [SYMBOL] [--up N] [--down N] [--open]
                                                # call tree (callers below, callees above) as text + JSON;
                                                #   --open shows it as a call-chain tab (c / right-click → Call chain in the UI)
nitro re trace TARGET [--arg N | --ret | --const] [--depth N] [--open]
                                                # value trace: where data comes from (below) / flows to (above),
                                                #   each function marked R/W; TARGET = global or 0xADDR, a function
                                                #   with --arg N / --ret, or a number with --const (t in the UI)
nitro re view                                   # what the RE window shows: tab, function, C line, call tree
                                                # agent mirror: status.mirror dir with names.tsv (editable, live), functions.tsv,
                                                #   callgraph.txt, view.txt, c/0x<addr>.c
nitro .                                         # detached editor in the caller's current directory
nitro myproject/src                             # open that directory as the startup workspace
nitro myproject/src/main.c                       # open main.c; Explorer starts in src; Back opens myproject
nitro /absolute/path/main.c                      # absolute file/directory paths also work
nitro README.md                                  # editable Markdown with a top-right Preview/Source toggle
nitro manual.pdf                                 # read-only PDF pages, page/zoom controls, scrolling
nitro -- -filename                              # -- ends option parsing for filenames beginning with -
nitro --foreground .                            # attached editor for debugging; returns when it exits
./zig-out/bin/nitro                              # launch the editor (window)
./zig-out/bin/nitro run --frames 300 --type "…"  # self-terminating smoke w/ injected typing
SDL_VIDEO_DRIVER=wayland ./zig-out/bin/nitro run --frames 300 --capture native.png # force native Wayland
SDL_VIDEODRIVER=x11 ./zig-out/bin/nitro run --frames 300 --type "…" # force X11 (uses XWayland inside a Wayland session)
./zig-out/bin/nitro run --vim                    # start in modal (vim-style) editing
nitro --font /absolute/path/to/custom.ttf        # override bundled JetBrains Mono Nerd Font
nitro --ui-state /tmp/nitro-profile.json         # use a separate persistent UI profile (also works with --frames)
nitro --no-ui-state                             # ignore saved UI choices and disable UI preference writes
./zig-out/bin/nitro run --frames N --script "C-p|type:ve.c|enter|wait:20"  # scripted keys, one action per presented frame
./zig-out/bin/nitro run --frames N --script "click:80,190|down:470,240|move:390,240|up:390,240" # pointer gestures in logical window coordinates
./zig-out/bin/nitro run --frames N --script "click:183,76|dclick:183,76|wait:60" # dclick = second press of a double click
./zig-out/bin/nitro run --frames N --script "wheel:80,250,0,-3|wait:120" # pointer x,y + wheel x,y; hover scrolls without changing focus
./zig-out/bin/nitro run --frames N --script "wait:30|rightclick:80,270|down|enter" # Explorer context menu; coordinates are logical window pixels
./zig-out/bin/nitro run --frames N --capture out.png [--capture-frame M]   # write a presented frame as a PNG, read back from the swapchain
./zig-out/bin/nitro run --frames N --window WxH …        # pin the logical window size (goldens; pair with the floating routing rule)
./zig-out/bin/nitro . --no-session                    # start fresh; neither read nor update directory session metadata
tools/visual/regress.sh [--update] [--one SCENE]        # golden-frame visual regression: 8 deterministic scenes on a generated /tmp fixture,
                                                        #   crops live regions (perf strip, clock) and hashes the band vs tools/visual/golden/*.png
tools/visual/with-routing.sh -- COMMAND                  # one smoke window moved to agent workspace 10 by pid (no global rule)
./zig-out/bin/nitro run --frames 900 --zoom 2.75 --type "…"  # fractional analytic-outline zoom smoke
./zig-out/bin/nitro run --frames 900 --hdr auto --type "…"   # scRGB HDR swapchain when the surface offers one (silently SDR otherwise)
./zig-out/bin/nitro run --frames 900 --hdr on --sdr-white 400 --type "…"  # HDR required (errors instead of presenting SDR); SDR white at 400 nits
./zig-out/bin/nitro run --frames 900 --file foo.c     # file-backed session, explicit-save persistence (Ctrl+S/--save-frame writes; nothing autosaves); C-family highlighting + live clangd diagnostics
./zig-out/bin/nitro run --frames 40000 --stream "…" --cps 45  # live streamed AI-edit demo to commit
./zig-out/bin/nitro run --frames 1600 --edit "TEXT" [--edit-revise "TEXT"]  # offline stream into interactive per-hunk review
./zig-out/bin/nitro run --frames 1600 --file foo.c --edit "TEXT" --edit-all --edit-decisions ar  # whole-file deterministic review smoke; a=accept, r=reject after a rendered control frame
./zig-out/bin/nitro run --frames N --file foo.c --save-frame M --type "…"  # deterministic explicit-save smoke: the real .save event path fires at presented frame M; post-save edits stay in memory (requires --file)
./zig-out/bin/nitro graph [--frames N] [--dir PATH] [--no-labels]  # 3D codebase-graph view: the scanned source tree as depth-tested geometry, 2D labels composed on top
./zig-out/bin/nitro demo [--frames N] [--window WxH] [--capture FILE] [--font PATH] # reusable-framework sample program: animated quads + text
./zig-out/bin/nitro morph                       # deterministic adversarial-stream demo (headless)
./zig-out/bin/nitro ghost                        # offline live ghost render/accept
./zig-out/bin/nitro stream                       # headless Phase 2 DoD: insert-expand + deletion-collapse invariant lines
./zig-out/bin/nitro replay [seed] [events]       # headless deterministic replay
./zig-out/bin/nitro extensions                   # what ~/.config/nitro/init.lua loaded: settings, commands, keys, languages, and any error
./zig-out/bin/nitro lsp-check PATH [diagnostics|hover]  # drive one real language server through the editor's own client
./zig-out/bin/nitro notebook convert analysis.ipynb analysis.py # self-contained percent-cell export; never overwrites
./zig-out/bin/nitro notebook convert analysis.py restored.ipynb # restore cells, metadata, attachments, and outputs
NITRO_PYTHON=/absolute/project/.venv/bin/python ./zig-out/bin/nitro analysis.ipynb # explicit selected kernel interpreter
nitro examples/experiment_lab.ipynb              # saved experiment comparisons and Data Lens walkthrough; opening executes nothing
./zig-out/bin/nitro login openrouter|chatgpt|claude    # browser OAuth; stores a mode-0600 credential in ~/.config/nitro/auth.json
./zig-out/bin/nitro logout openrouter|chatgpt|claude   # remove one browser-login credential
./zig-out/bin/nitro auth                              # show browser-login status without exposing tokens
./tools/lsp/install.sh                           # manual bulk install of pinned npm servers and ZLS into ~/.local/share/nitro/lsp
                                                 #   (the editor installs only the accepted language on first open)
./tools/languages/install.sh                     # manual bulk install of pinned Babashka + Chez and the tree-sitter-zig grammar
./tools/go/install.sh                            # manual install of Go/gofmt + 24 Go tools (first Go open prompts first)
./tools/go/install.sh --check                    # report Go toolbox availability; no writes or downloads
python3 tools/go/test-install.py                 # offline Go installer checks (isolated fixtures)
./tools/lsp/test.sh [--download] [--strict]      # every configured server against a fixture; SKIP for ones not installed
./tools/lsp/test-python.sh [--download] [--strict] # Python syntax/semantic diagnostics, hover, and save-time formatting
python3 tools/test-notebook-output.py --strict # real selected-kernel output checks; no downloads, NumPy optional
./zig-out/bin/sidecar                            # stdio JSON-lines AI daemon, protocol v1 (src/ai) — driven by the editor; probe manually by piping JSON lines
```

Directory sessions (2026-10-06): ordinary editor launches and `run` restore the
last normally closed session for the canonical startup directory. A positional
file uses its parent directory; `--file` retains the caller's startup directory.
Explorer navigation does not change this identity. Metadata is versioned JSON
under `nitro/sessions/<SHA-256-of-directory>.json`:

| Platform | Configuration root |
|---|---|
| Linux / other POSIX | Absolute `$XDG_CONFIG_HOME`, otherwise `$HOME/.config` |
| Windows | `%APPDATA%`, otherwise `%USERPROFILE%\AppData\Roaming` |
| macOS | `$HOME/Library/Application Support` (storage support; no editor renderer yet) |

Normal shutdown atomically replaces the metadata; startup and teardown perform
the IO, never the frame loop. Restored state includes initialized workspace
slots and their active slot, binary split layouts, focused pane/fullscreen,
editor/terminal/Explorer/chat font scales, shared chrome scale, sidebar width
and manual-sizing state, terminal height, AI pane width, surface visibility/focus,
ordered file buffers, active buffer, and byte cursors. An explicit filename wins active-buffer
selection without discarding remembered buffers. Missing/unreadable files are
skipped without recreation; invalid metadata is reported and startup uses the
default layout. Concurrent instances publish complete snapshots, with the last
normal close winning. POSIX session files use mode 0600.

Every editor startup chooses keyboard focus anew: editor first, then an open AI
pane, visible terminal, visible Explorer, and finally the remaining pane. This
overrides restored focus only at launch, including launches without a filename;
interactive workspace switching still restores its own focus. Fullscreen follows
the selected startup pane without changing the saved split layout.

Drag Explorer's right border, the terminal's top border, or the AI pane's left
border to resize it without changing keyboard focus. Each divider has an 8-pixel
slate rail and brighter rounded center grip. Explorer keeps a 56-drawable-pixel hit buffer on
its own side; sides where text or controls begin (document, terminal tabs, AI pane) get 12, so
clicks on a line's indentation or last rows place the caret instead of resizing.
Terminal height and AI
width are workspace-owned, persist with UI preferences and directory sessions,
and clamp to leave usable document space when the window gets smaller.

This is presentation metadata, not an autosave: file contents are reloaded from
disk/WAL, Scratch reopens empty, and undo/layout history, selections, scroll,
Explorer expansion/navigation, AI conversations, terminal history and running
commands are not serialized. A remembered visible terminal starts a fresh
shell in the initial directory. `--no-session` bypasses both loading and saving.
Scripted `--frames` runs and `--no-ui-state` also bypass directory sessions, so
disposable typing/capture commands cannot reopen and save a remembered file.
Directory presentation overrides global appearance; explicit `--zoom` overrides
both. Transient sidebar previews reopen as empty Scratch rather than pinned files.
Delete a directory's JSON file while its editors are closed to reset its presentation.

Native Linux builds copy `nitro` and `sidecar` into `/usr/local/lib/nitro/`,
install the terminal launcher at `/usr/local/bin/nitro`, and install the application-menu entry
at `/usr/local/share/applications/nitro.desktop`. The bundled font's OFL notice
is installed beside the editor as `JetBrainsMonoNerdFont-OFL.txt`, including
local and Windows build artifacts. Compilation stays unprivileged;
only the completed installation step uses sudo, and unchanged builds skip that
step's writes and password prompt. `-Dsystem-prefix=PATH` changes this destination.
When `nitro` on PATH resolves to another Nitro installation (for example a
`~/.local` one from `tools/install-system.sh … ~/.local` earlier on PATH), the
automatic install refreshes that installation first, so `zig build && nitro`
always starts the new build.
Explicit `-Dtarget`, custom `--prefix`, and `DESTDIR` disable automatic system
installation unless `-Dsystem-install=true` is passed; system installation is
supported only for native Linux targets. The installed `nitro` launcher detaches bare and positional file/directory
launches into a new session, disconnects terminal input/output, and appends
diagnostics to `${XDG_STATE_HOME:-~/.local/state}/nitro/launcher.log`.
Closing the calling terminal leaves the editor running. `nitro --foreground`
(or `nitro --foreground PATH`) stays attached; explicit subcommands, including
`run`, `graph`, `version`, authentication and notebook conversion, retain their
foreground behavior and exit status. Direct `zig-out/bin/nitro` launches remain
foreground. Both authentication commands and AI
requests resolve the sidecar beside the actual executable, including symlink
launches. `--sidecar PATH` remains an explicit override for AI requests.

Linux startup prefers native Wayland and falls back to X11 when Wayland is
unavailable. This keeps the framebuffer at the display's pixel density on
Sway and other HiDPI Wayland desktops, even without the `fifo-v1` protocol
that SDL's automatic backend preference requires. `SDL_VIDEO_DRIVER` and
the legacy `SDL_VIDEODRIVER` remain explicit overrides.

Positional file/folder launches accept the same editor options as `nitro run`,
for example `nitro myproject/src/main.c --frames 600 --capture launch.png`.
The requested directory, or a file's parent, becomes the startup working
directory before editor workers begin; the file picker, search, terminals, and
Explorer therefore start there together. Relative `--capture` and `--sidecar`
paths still resolve from the caller's original directory. Back opens the parent
shown in Explorer and Forward returns to the previous directory while the
opened document stays in its pane. Reserved subcommand names can be opened as
paths using `./name` or `-- name`.

Python notebooks (`.ipynb`, nbformat v4) open in a native cell canvas: code and
rendered Markdown cards, clickable per-cell run controls, execution counts,
inline text/error/PNG output, and a responsive Run all/Stop/Restart/+ Code/+ Text/
Clear toolbar. Click Markdown or Edit to edit it; Done or Ctrl+Enter renders it.
Cell selection, kernel activity and output arrival use critically damped springs.
Each text output has a click-to-copy icon, with green success feedback. The canvas
shows only the cell's own text/errors/plots, without comparison controls or a
namespace inspection panel. A final top-level expression displays its value and
is exempt from the unused-expression warning; real errors remain visible.
Cell geometry drives pointer placement, selection, caret/IME, completion and
scrolling; ordinary deletion cannot consume a hidden boundary. Python exports
and cell-marked `.py` buffers retain percent-cell sources (`# %%` for code,
`# %% [markdown]` and `# %% [raw]` for other cells). A hidden,
versioned comment footer makes exported `.py` files self-contained; preserve it
and the marker identities to round-trip metadata, IDs, attachments and outputs.
Conversion needs no Python packages and never executes cells. Actual execution
uses the selected interpreter with `ipykernel` and `jupyter_client` installed
explicitly in that environment. Ctrl+Enter runs a cell; Shift+Enter runs and
advances. M-x exposes run-all, interrupt, restart, cell navigation/insertion,
output clearing, and non-overwriting sibling-format exports of unsaved text.
Native output previews show text, errors and PNG plots; HTML/JavaScript remain
inert. Outputs are saved in notebook JSON through the existing WAL protocol and
are undoable. Source edits invalidate that cell's outputs/count. Kernel state
stops on buffer switch while source/output/undo state remains parked; opening
never executes code. Cell-marked sources skip whole-file format-on-save.
See `EXTENDING.md` → Python notebooks for commands, safety and preview limits.


Windows x64 (PowerShell; downloads the pinned Zig archive on first use, verifies its SHA-256,
then builds `nitro.exe`, `sidecar.exe`, and copies the vendored `SDL3.dll` beside them):

```powershell
powershell -ExecutionPolicy Bypass -File .\build_windows.ps1
powershell -ExecutionPolicy Bypass -File .\build_windows.ps1 -Doptimize=fast
.\zig-out\bin\nitro.exe
```

Note: `--edit-decisions` only injects a decision after a presented frame actually drew a hunk's
inline controls on screen — an off-screen selected hunk receives no decision until review
scroll-follow brings it into view.

Keybinds (interactive): arrows move the cursor (Up/Down keep the byte column); Ctrl+Alt+Up/Down add a cursor on the adjacent line at the same byte column, and Ctrl+Alt+Backspace removes the newest secondary cursor. While multiple cursors exist, ordinary typing, deletion, newline, movement and Home/End apply to every cursor; undo/redo remains one transaction.
Clipboard: Ctrl+V and Ctrl+Shift+V paste literal system clipboard text, including in Vim normal
and insert modes; Ctrl+C and Ctrl+Shift+C copy the current selection. Vim y/yy/Y and all
yank motions publish to the system clipboard, as do Vim deletes/changes that fill the unnamed
register. Vim p/P read the current system clipboard, retaining local linewise-yank semantics;
external text ending in a newline is treated as linewise. In visual/visual-line mode p/P replace the
highlighted range with that text instead (one undo step; each selected row for a block selection) and
leave the clipboard intact. An empty clipboard pastes nothing.
Ctrl+Alt+V opens Vim visual-block selection. In a focused terminal, Ctrl+C remains interrupt,
both paste shortcuts send clipboard text to the shell, and Ctrl+Shift+C does not copy a hidden
document selection.
Mouse input: left-click places the caret, double-click selects the word under the pointer (a Vim visual selection in modal editing; a second press within 400ms and 4px also counts, whatever click count the platform reports), left-drag selects text, and typing or Backspace/Delete replaces/removes the selection through one undo step. Wheel/trackpad input scrolls the surface under the pointer (Explorer, document/preview, AI pane, terminal, picker, or completions) without changing keyboard focus; clicking changes focus. Explorer keeps its header/footer fixed and every expanded row is reachable; terminal history scrolls independently per tab. Shift+arrows extend a selection. Wheel and trackpad deltas drive the same critically damped scroll spring, preserving fractional-pixel motion; a new keyboard/caret action resumes cursor-follow.
Resting the pointer on a word in the document for 350ms highlights every whole-word
occurrence of it in the visible lines (a quiet background beneath any selection); the idle
loop wakes at that deadline, and the hovered word is part of the redraw fingerprint. The lit
word follows the pointer, not the text under it: wheel scrolling keeps it, moving within the
same word keeps it, and only moving onto another word (or switching documents) clears it.
Pointer capture starts only from a real left-button press. Button-free motion,
release polling, and focus loss cancel a missed release without inventing a new
drag; overlays cannot retain document capture. A plain caret click clears an old
selection, including Vim visual mode. Native release uses its final position;
recovered releases do not extend selection to a later hover position.
Click and drag columns use the editor pane's font scale and convert logical mouse coordinates to drawable pixels once; shared chrome sizing never affects text hit testing.
Ctrl+= / Ctrl+- / Ctrl+0 scale the current pane's font at runtime (exact outlines, no re-upload);
hold Shift with those chords to scale every pane and the shared tabs/status/overlay chrome in the
active workspace;
Meta+Q opens the fuzzy file picker and Alt+X (M-x) the command palette — inside
either, Ctrl+P/Ctrl+N and the arrows move the selection, Enter accepts, Escape
closes. In the file picker, Enter on a non-empty query with no existing match
creates that filename and opens the empty file. Spaces in M-q and M-w queries
are ignored for fuzzy matching, so `helworldc` and `hel world c` rank files
identically; the typed query remains unchanged for new filenames. Long queries
scroll horizontally to keep the caret visible without covering the match count.
Long file results keep the filename visible after an ellipsized directory prefix
(`examples/…/hello_world_main.c`); other rows truncate within the picker border.
Language-server completions open automatically after
100ms of typing silence once two identifier characters are typed, or right after `.`, `::`
or `->` (member/scope access lists members with nothing typed yet), (Python waits for Pyright's first analysis result); Ctrl+Space requests one
immediately. Suggestions use the file picker's subsequence fuzzy ranking, with LSP semantic order
breaking near ties, so `sip` can find `SaveIfPositive` while locals and in-scope symbols stay favored.
Normal subsequence matches precede bounded ASCII typo/transposition and suffix corrections.
For Python root imports (`import pytorch`, `from pytorch`), a background pass indexes
modules in Nitro's selected interpreter and startup project, so `torch` can appear even
when the server filters it out. Discovery never imports candidate packages or changes the
LSP document. The session caches this index; restart after installing new modules to refresh
correction candidates. Dotted members, aliases, and `from … import` symbols remain server-owned.
Tab replaces the complete typo identifier, including text after the caret; explicit server
replacement ranges still take precedence. Interpreter discovery failure leaves normal LSP
completion available. Unicode identifiers retain normal matching, without byte-level correction.
Ctrl+P/Ctrl+N move through suggestions without moving the caret. Tab accepts the selected item;
Enter inserts a newline. Escape dismisses and leaves Vim insert mode in the same action.
Arrows, Home/End, and Shift-navigation dismiss and move/select normally. Acceptance and
dismissal invalidate pending responses and stay closed until a subsequent edit or explicit
Ctrl+Space request. When no LSP suggestion is visible, Tab accepts AI ghost text if
present and otherwise inserts a literal tab. `editor.settings.tab_width` sets its display width (1..16, default 4),
and a language's `tab_width` overrides it. Python Enter and normal-mode `o` use
logical statement structure, preserving the complete indentation even when the
caret is inside its prefix; suite colons add one tab, and an empty line continues
the previous non-blank statement instead of its own column. Escape dismisses;
Ctrl+F opens the non-modal find bar; typing highlights literal matches and
shows the current/total count, Enter advances with wraparound, Up moves to the
previous match, and Escape or Ctrl+F closes it while keeping the current match selected.
C/C++ normal-mode `o` adds one tab after an unmatched opening brace, ignoring
braces in comments and literals; an empty line continues its enclosing block's
first code line instead of the outer column the line happens to carry. Other
languages' `o` on an empty line continues the previous statement's indentation.
Opening the line and its indent is one undo step.
Line numbers default to on. M-x `toggle line numbers` changes the document gutter
(remembered in `ui.json`; `editor.settings.line_numbers` sets the default).
Buffer tabs accept clicks in the gaps between them, the top padding, and 6px
below the tab row.
M-c opens a project-wide text search in the same picker window (native Zig scan —
no external grep): rows show a dim directory, blue filename and amber line number in an
aligned column, then the matched source with each query occurrence highlighted; they stream in while the search runs,
and Enter opens the hit's file at its line. M-[ and M-] jump to the previous or
next whole-word occurrence of the word under the cursor, wrapping; while an AI
timeline is visible the same chords scrub the timeline instead.
For `.py` and `.pyi`, syntax highlighting uses the vendored Python grammar and
the managed Pyright server. The first Python file opened in a Nitro session
runs the language-support check; **Yes** on its prompt provisions Pyright, Ruff,
and Black on a worker. The editor remains interactive while it runs, and the
server starts automatically when ready. In M-x, `lsp status` reports startup/readiness,
`lsp restart` reopens the configured server, F12 / `lsp goto definition` opens
the current symbol's definition, and Shift+F12 / `lsp find references` opens all
local-file references in the fuzzy picker. M-s / `lsp list symbols` asks the server for
the open document's symbols (textDocument/documentSymbol; hierarchical results are flattened
with their container) and lists them in the fuzzy picker with kind, container and line;
Enter jumps to the symbol's name and centers it. `./install_arch_dependencies.sh`,
`./install_fedora_dependencies.sh`, and `./install_debian_dependencies.sh` provide
editor prerequisites only; language support installs from the first-open
**Yes / No / Never** prompt or M-x `install language support`. **Never** persists
in `nitro/language-support/declined`, and scripted `--frames` runs never prompt.
Zig highlighting uses tree-sitter-zig, which no distribution packages: on Linux the first
`.zig` open prompts once, then **Yes** runs the embedded `src/editor/zig_grammar_install.sh` on a worker (pinned release,
SHA-256 checked, compiled with clang/cc/gcc into `${XDG_DATA_HOME:-~/.local/share}/nitro/tree-sitter`,
log `zig-install.log` there). While a missing grammar builds, a card centered over the document
shows a spinner, the current step (download, verify, compile, install; the script writes
`.zig-install-stage`, polled by the worker) and an easing progress bar; a toast reports success
or failure. Work the user waits on is centered; incidental toasts stay at the top right. Every
open `.zig` buffer reparses with the grammar as soon as it lands; setup installers run the same script.
On Linux, opening the first Go file prompts once; **Yes** starts the background
check/install of Go, gofmt and the complete managed Go toolbox. The editor
starts gopls as soon as it is available, while optional tools finish. Setup
scripts no longer install Go. Existing commands are retained; missing tools are
exposed through `~/.local/bin` and resolved directly for LSP, including a
managed Go compiler.
Failed setup leaves editing available; M-x `lsp restart` retries, with details
in `${XDG_DATA_HOME:-~/.local/share}/nitro/go/install.log`. See `EXTENDING.md`.
An installed `ctags` provides an LSP-independent definition index. In M-x,
`tags generate` runs `ctags -R -n` for the startup project and atomically writes
its `tags` file; `tags reload` re-reads every `tags` file from the startup
directory up to `/` (Vim's `tags=./tags;`), nearest first, so a nested tags file
never hides the project's. Plain `ctags -R` pattern addresses and `-n` line
numbers both work; files up to 1 GiB load (ESP-IDF's 225 MiB / 1.57M tags in
about 0.5 s on the worker, kept in memory at roughly the file's size).
`tags status` reports the index size. `tags find` always uses the index,
loading it first if needed. `tags mode` closes the current LSP client and disables its
diagnostics and completions; F12 and Vim `gd` then resolve the word at the cursor
through the index, opening a picker when several definitions match. `lsp mode`
restores the language server for the open file. Shift+F12 references are LSP
only because ctags indexes definitions. The bottom bar shows `LSP` or `TAGS`
for the active mode. Tag generation and parsing run on a worker; a missing
`ctags` executable is reported without changing the current index.
LSP diagnostics render severity-colored underlines plus one quiet explanation per
starting line in the unused right side of the document. Errors take precedence;
messages use their first line and truncate safely, or disappear when insufficient
space remains, without covering code or evaluator results. Accepted same-version
publications refresh both underlines and explanations. Diagnostics are hidden while
the document changes and appear after about 650ms of typing silence.
Diagnostic explanation ownership follows the active buffer slot as well as its
generation; switching to an unknown/empty file clears the previous LSP snapshot.
Server explanations use an explicit `LSP:` prefix and align to the actual document
right edge, excluding the visible AI pane, while preserving source clearance.
Status toasts are reserved for editor actions and failures: a banner at the top
right under the buffer tabs, fading after about three seconds. Drag-selecting
text copies the selection; the copy glyph copies the complete message and turns
light green only when clipboard setting succeeds. Changed/expired messages reset
copy feedback and selection before drawing.
PDFs open directly in a read-only page viewer from CLI paths, the tree, or the
picker. The top-right toolbar contains previous/next page, current page/count,
and zoom controls. Wheel/trackpad scrolling and arrow keys pan the page; `j`/`k`
also scroll vertically. Poppler's `pdfinfo` and `pdftoppm` run on a cancellable
worker; the Arch installer includes `poppler`. Markdown (`.md`/`.markdown`,
case insensitive) starts as source. Its top-right **Raw | Preview** control
highlights the current mode; click **Preview** to render or **Raw** to edit.
Unsaved text, undo, cursor, and source scroll stay intact; preview mode/scroll belong to the buffer.
The vendored MD4C parser and native layout run on the worker, with visible
cached primitives composed by the owned GPU renderer. Headings, bold/italic,
links, lists/tasks, quotes, fenced/indented code, tables, rules, and entities
render; image embeds show their alt text and HTML remains literal. Preview is
limited to 4 MiB; PDF pages rasterize to a maximum 1600-pixel long edge. Viewing
never journals or saves PDF bytes, and typing in a preview does not edit text.

Binary files opened from the tree or picker are detected from a bounded UTF-8/
format probe before syntax highlighting. Nitro opens a read-only text notice
with the path and detected format instead of parsing executable bytes; on
Linux it runs `file --brief --mime-type`, while Windows runs an equivalent
concise PowerShell `Get-Item` query; the result is shown directly instead of
making the user run a command.
Diagnostic underlines paint errors over overlapping warnings. For Python's
undefined-statement-head plus missing-separator recovery (e.g. `reurn x + y`),
the view prioritizes the undefined name and hides secondary unused-expression
and same-function missing-return underlines. Full server diagnostics remain
intact; unrelated return-type errors and warnings are not disabled. Zero-width
diagnostics at line ends and on empty lines draw a visible error tick. Python's
syntax worker also publishes missing/error nodes independently of LSP readiness.
Multiple Nitro processes may open the same file writable. Saves acquire a short-lived
per-file lock only for the atomic WAL/checkpoint; a concurrent save reports a
non-modal conflict without discarding local text. External saves are adopted
automatically within the file-follow interval, with one undo step and no prompt.
Explorer selection precedence: only one row gets the selected fill/accent. When Explorer
owns keyboard focus it is the selected node; otherwise it is the active document's file.
Hover stays visually quieter and the active document's modified dot is independent.
The Meta-e file tree reserves its sidebar width from the document viewport, so text, carets, selection geometry, and mouse hit testing begin to its right. The slate sidebar has an Explorer heading and shortcut keycap, raised SSH/Docker connection tiles with terminal/container marks, conventional back/forward arrows followed by inset page-plus/folder-plus creation controls, then the current project name. Its roomier rows use analytic disclosure triangles, blue folders, restrained file-type colors, indentation guides, and rounded hover/selection backgrounds. Icons and indentation scale with the sidebar font. The active file is highlighted and shows a dot when modified; long names end in an ellipsis. Clicking a directory expands/collapses it, double-clicking its name/icon opens it, and single-clicking a file opens one replaceable preview. The preview is pinned into the buffer list only by double-clicking it or by the first edit; clicking another file first replaces it. Disclosure-triangle clicks always toggle. A dedicated lazy worker reads only the root and expanded directories, including empty folders, then swaps the complete root and rows together; failed navigation retains the previous tree and reports an error. Expansion and visibility participate in idle redraw detection. The footer reports visible items (including directories). The connection prompt replaces the sidebar action row; opening a tile preloads the latest target for that kind, and Ctrl-P/Ctrl-N cycle separate in-session SSH or Docker histories. Creation controls open the centered filename prompt with Ctrl+A/B/D/E/F readline editing. Typing while the tree owns focus finds: the query (shown in the footer) selects the next visible row whose name contains it, ignoring case; Up/Down step between matches, Backspace edits the query, Escape restores the selection and the normal footer, and Enter opens the selected file or toggles a directory. (Letters therefore no longer trigger creation; use the toolbar buttons or M-x `create file`.) The sidebar auto-sizes within 280–480 drawable pixels and remains manually resizable per workspace; M-q also creates a missing filename and opens it with document focus, ready to type. Only the current keyboard owner presents focus chrome: the tree receives a theme-blue outline, while the document caret, secondary carets, IME target, and completion panel are absent whenever another surface owns input.
Files created through the sidebar, M-x `create file`, or a nonmatching M-q query
open as pinned buffers immediately. Switching to Scratch or another file retains
the new buffer before its first edit; directory creation only refreshes Explorer.
Right-click a folder in Explorer for **Open in File Explorer**, **Open in Terminal**,
**Copy Relative Path**, and **Copy Absolute Path**. Files offer both copy actions;
the project heading and empty list space target the displayed root folder.
Relative paths start at the startup workspace directory, including after Explorer
navigation; copying that directory yields `.`. The menu supports hover, Up/Down,
Enter/Tab, Escape, and outside-click dismissal. Desktop launches run on a worker:
Linux uses the default file manager and `xdg-terminal-exec` when available, with
installed terminal fallbacks; Windows uses Explorer and Windows Terminal.
The selected SSH/Docker tile stays highlighted while its target input replaces the action row below. The input has a blue focus outline and a blinking text caret at the end of the visible target; long targets scroll horizontally to keep the caret visible. Clicking another tile switches the selected target. Clicking outside the input row closes it and routes that click to the file tree, editor, or terminal; the focus outline or caret follows the clicked surface.
The file tree begins alongside the buffer-tab row, filling the sidebar from the top chrome edge while document tabs and content retain their own geometry.
Interactive sessions hide the top performance strip to keep editor space clear. Scripted `run --frames N` sessions retain it for deterministic captures and diagnostics; exit-time `RunStats` remain available for automated checks. The bottom bar contains only spaced workspace chips on the left, local time on the right, and the current basename centered when those edge groups leave room. Top buffer tabs have padded labels, explicit boundaries, an active underline, and ellipses for clipped names or overflow.
Meta+W opens the same fuzzy picker over open buffers; Meta+O and Meta+I move backward and forward
through the visited-buffer history. Meta+1…9 switches editor workspaces. A workspace's first visit deep-clones the
current pane tree; later switches restore its own split geometry, focused pane,
fullscreen state, layout undo history, file-tree presentation, selected terminal
tab, terminal visibility/focus, and pane-local font scales. Pane mutations never cross workspace slots.
Buffers belong to workspaces (2026-10-29): a buffer joins the workspace it is activated in, and
the tab bar, M-w, M-o/M-i and `:bn`/`:bp` show only the current workspace's buffers. A fresh
workspace starts on one empty `[scratch]` buffer; returning to a workspace reactivates the buffer
it last showed. Opening the same file from two workspaces shares one buffer in both. Killing a
buffer falls back to another of the workspace's buffers, else a new scratch. Membership is
session-local: on startup every open/restored buffer belongs to the starting workspace. Clicking
a workspace chip in the bottom bar switches to it (the compact large-scale bar is not clickable).
Switching documents (tab, Explorer, picker, workspace) presents the new caret and scroll
position instantly; only motion within one document animates.
M-f is always Nitro's focused editor/terminal fullscreen toggle, including while a
terminal owns input; it is not forwarded as shell Meta-f. Fullscreen hides other
surfaces without changing their saved visibility or sizes; a second M-f restores them.
The terminal retains its shell/tab. Fullscreen remains workspace-owned through the
existing pane tree; no separate visibility snapshot is persisted.
`M-x switch workspace` opens the same nine-slot selector. Ctrl+T creates a terminal
tab; terminal and clean-buffer closing remains available from M-x. M-m opens
the detected `$SHELL` on Linux (falling back through installed shells) or a ConPTY-backed
system PowerShell on Windows (falling back to `cmd.exe`), focuses its terminal pane,
and draws a terminal caret there. Meta+Q, M-x, and Meta-e are Nitro
commands; shell line editing chords Ctrl+A/B/D/E/F and Meta+B/D/Backspace are
forwarded to the focused terminal, while workspace switching, pane focus, and
history in the fuzzy picker before starting the command in a bash terminal;
M-u runs `run-last-shell-cmd` immediately. In the M-U history picker, Enter or
Tab on a listed command picks it into the editable query instead of running it —
modify it (e.g. a different filename) and Enter again submits; Enter on the
already-picked text runs it directly.
focus back to it.
Ctrl+S explicitly saves a file-backed session (Ctrl+E requests a streamed AI edit of the
cursor's current line; live sidecar session required — `--ai-provider`/`--ai-model`/`--ai-base-url`
as with completions). Once its post-stream hunk review
appears, Alt+Up selects the previous hunk, Alt+Down selects the next hunk, Alt+Enter accepts the
selected hunk, and Alt+Backspace rejects it.
While an AI request or streamed edit is visible, Alt+[ and Alt+] scrub the bounded
workspace timeline shown in the right panel; scrubbing changes presentation only.
In Vim normal/visual mode, `>>` and `<<` indent or outdent complete lines by one
literal tab. Tabs are one caret/deletion step regardless of their display width.
Python converts leading spaces consistently to tabs on editing through a separate
undoable transaction; multiline literal contents are preserved. Ctrl-Backspace/
Meta-Backspace outdent one unit within indentation and delete a word in text.

Scheme (`.scm`, `.ss`, `.sls`): the command palette evaluates the form at the
cursor or the buffer, Ctrl+. macroexpands the form, M-d describes the symbol at
the cursor, and M-r opens a raw Chez REPL terminal tab. Evaluation runs in one
stateful crash-isolated Chez child; results fade in beside the source line and
are dropped when the document changes.
Clojure/Babashka (`.clj`, `.cljs`, `.cljc`, `.bb`): the command-palette form /
buffer actions plus Ctrl+./M-d use one stateful crash-isolated `bb` child (falling back to `clojure`
or `clj` when configured), and M-r opens `bb repl`. The Clojure evaluator
supports definitions, macroexpand, symbol describe, completion, captured
stdout, and generation-anchored inline results.
configuration and explicit editor events — never on the frame path, never in
drawing. `src/editor/extensions.lua` is the whole public API (`editor.settings`,
`editor.command`, `editor.bind`, `editor.on`, `editor.language`), documented for
users in `EXTENDING.md`; deliberately none of it is named after vim's autocmd
vocabulary. Every built-in M-x name is accepted unchanged by `editor.bind` and
`editor.run`; bindings independently scope by registered language and Vim state,
with omitted/`general` scopes applying everywhere and more-specific scopes winning.
Callbacks return a list of requested actions, which the runner
applies through the command layer like any other mutation, so an extension edit
is undoable and cannot corrupt UTF-8. Every Lua entry point goes through
`nitro_lua_call` (`src/editor/lua_budget.c`), which arms a count hook and errors
out of a runaway callback instead of hanging the editor. Only
`~/.config/nitro/init.lua` and its `plugins/` directory are loaded — a project
directory never executes code. Language packages live in `src/extensions/`;
`src/extensions/languages.lua` carries the 20 shipped language/server entries and
`src/extensions/c/highlights.scm` the C highlight query the core used to embed.
Format on save: explicit saves and scripted batch-driver saves run
`clang-format` for C/C++, `ruff format` (falling back to `black`) for Python,
and `rustfmt` for Rust. C/C++ uses literal tab indentation at the language/global
`tab_width`, overriding clang-format's `UseTab`, `IndentWidth`, and `TabWidth`
while inheriting other project options. C/C++ Enter and Vim `o`/`O` preserve the
exact existing prefix; an unmatched opening brace adds one tab, ignoring literals
and comments, and a blank line continues the enclosing block's indentation
instead of its own column. Python tooling is provisioned on first Python open after the prompt;
a missing or failing formatter never discards the buffer, and the original
bytes are saved.

Jump landing (2026-10-29): every navigation jump — LSP/`gd` definitions, tag definitions,
references, M-s symbols and M-c search hits — centers its line in the same frame (cross-file
jumps open already centered) and lights the line with an accent band that holds briefly and
fades out over 700ms (`jumpFlashAlpha`); the idle loop keeps drawing while it fades.
Horizontal scroll (2026-10-29): source lines longer than the text area scroll sideways to
keep the caret visible with four columns of context (`horizontalFollow`, its own spring,
snapped on document switches); the gutter is drawn outside the text clip, and mouse hit
tests, hover and carets use the scrolled text origin.
Highlight continuity (2026-10-29): on each edit the highlighter shifts its current token spans
through the change (span starts move past inserted text, ends do not) and keeps painting them
until the reparse for the new generation lands, instead of rendering the document unpainted
for the frames in between. Structure queries (`syntax()`) still require the exact parse.
Undo floor (2026-10-29): an opened file's text arrives through one seed transaction, which
`EditorState.sealHistory` then removes from undo/redo (the generation is kept), so undo can never
empty a freshly opened file; the same applies to binary-notice buffers.
Buffers (2026-09-08): `src/editor/buffers.zig` holds every file the session has
opened but is not showing — each with its own `EditorState` (text, undo history,
cursors), highlighter, journal and modified flag. Opening a file swaps those
wholesale, so switching away from unsaved work no longer refuses or discards it;
`Meta+W` opens the same fuzzy buffer picker, `Meta+O`/`Meta+I` walk its visited
history, and `Ctrl+Shift+B`, `:buffers`/`:ls`, and `:bn`/`:bp` remain compatible
access paths. Quitting warns while any buffer is modified. Meta+Shift+K kills
the current buffer; when it holds unsaved changes a "Save Changes ?" prompt
appears (Yes is preselected: h/l or ←/→ move, Enter/Click applies, y/n also
work) — Yes saves the file and then closes the buffer, No closes discarding.
With nothing unsaved the buffer closes immediately, switching to the oldest
parked one, including the untitled startup buffer. A memory-only buffer cannot be saved, so Yes there keeps it open
and only No discards. `swap pane up` (formerly Meta+Shift+K) remains reachable
from M-x. A language server is re-pointed with didClose/didOpen when the new
file uses the same server command (`serverServes`). Process startup and teardown
for other languages run on the lifecycle worker; generation tags reject stale
startup results after another file switch.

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
(`src/framework/pacing.zig`, shared by the editor and `App`)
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

Modal editing (2026-09-06): Nitro starts in vim-style modal editing by default; `--vim` remains an explicit
affirmation, and "toggle vim mode" (also kept as "toggle modal editing") in the palette switches it at runtime.
`src/editor/modal.zig` is a pure state machine — keys in, `Effect`s out — so
every motion, operator and count is tested against a plain string, and the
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
Added 2026-10-29: Ctrl+D/Ctrl+U (normal/visual) and Meta+./Meta+, (any mode,
repeatable) move the caret and the view half a screen, so the caret keeps its
row; they scroll Markdown preview/PDF views directly. `zz` centers the caret
line. `/` and `?` search incrementally, like nvim: each typed character moves the caret to
the nearest match from where the search started (wrapping), Backspace re-finds from there,
Escape (or backspacing out of the line) returns to the start, and Enter stays on the shown
match; `n`/`N` continue from it. The bottom bar shows the line with its `/` or `?` prefix.
Keyboard line scrolling (holding j/k past the scroll margin) uses a 6Hz
spring with the caret's vertical motion matched to it, so held keys glide
instead of stepping once per key repeat; half pages and `zz` use the caret's 12Hz.

The selection lives in `EditorState.selection_anchor` — a compatibility offset
cache backed by a persistent rope anchor — not in the modal engine, so the view
has one place to read and a future non-modal selection uses the same field. The
engine only says when to set and drop it. Edits still dismiss their live
selection; undo restores a selection consumed by that edit, while a selection
made afterward follows both rope endpoints through an undo. What the view
HIGHLIGHTS is `Modal.highlightRange`, the same range the operators consume:
vim's visual range includes the character under the cursor, and drawing the
raw anchor↔cursor span would show one character less than `d` removes.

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
default face is the bundled JetBrains Mono Nerd Font regular TTF (Nerd Fonts
v3.4.0 / JetBrains Mono 2.304), shared by all editor surfaces and graph labels
on Linux and Windows. `editor.settings.font_path` and `--font PATH` override it.
Interactive pane/chrome zoom, Explorer width/visibility, selected workspace and
modal-mode choices persist through a worker in the user's `nitro/ui.json` config
profile, independently of source-file saves and without rewriting `init.lua`.
Scripted `--frames` runs ignore this state unless `--ui-state PATH` is supplied.
C/C++ grammar sources are built in; Ctrl+S and M-x `format buffer` use installed
`clang-format`, including uppercase and C++ module suffixes.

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
the routing that keeps them away from the user's foreground must be installed per smoke batch —
not persistent config and not app behavior. The editor binary is test-agnostic (no smoke titles,
no test-only behavior), and `~/.config/hypr/hyprland.lua` carries no nitro rule, so a
user-launched interactive nitro is an ordinary focusable window on the current workspace.

REVISED 2026-09-11: the `hl.window_rule` eval form below was the documented mechanism, but on
today's Hyprland 0.56.2 it is a silent no-op — `hyprctl eval` returns `ok`, yet windows keep
tiling on the current workspace (measured repeatedly, including a clean `hyprctl reload` before
the eval). What DOES work is a rule registered once per batch and verified by capture size, not
by `hyprctl clients` (which reports logical sizes and stops listing a floated, never-focused
window a couple of seconds after it maps, even though the surface stays alive):

```sh
# install once per batch (persistent until the next `hyprctl reload`)
hyprctl eval 'hl.window_rule({ match = { class = "^nitro$" }, workspace = "10 silent", no_focus = true, no_initial_focus = true, float = true, size = "1280 800" })'
hyprctl reload   # drop the rule again as soon as your smokes are done
```

Caveats measured today: rules registered through `hyprctl eval` DO survive past the eval (the
earlier "vanishes when the eval returns" suspicion was wrong — windows map routed instantly),
but they must not be trusted blindly; `tools/visual/regress.sh` validates routing by checking
the capture is exactly 2560x1600 (1280x800 logical at this monitor's 2x scale) and fails loudly
otherwise. When a rule cannot be used, per-window dispatch does work and can scope by pid so a
user-launched nitro is never touched:

```sh
hyprctl repl 'pcall(hl.dispatch,"movetoworkspacesilent","pid:<PID>,class:^nitro$")'
hyprctl repl 'pcall(hl.dispatch,"setfloating","pid:<PID>,class:^nitro$")'
hyprctl repl 'pcall(hl.dispatch,"resizewindowpixels","1280,800,pid:<PID>,class:^nitro$")'
```

NEVER target `class:^nitro$` without a pid scope while a user nitro may be running — the user's
window is the same class. One scripted-input consequence of routing: an unfocused window does
not stop `--script` injection (script events are appended to the harness queue directly, not
squeezed through SDL keyboard focus) — verified with `M-c`/`M-e`/`M-q` scenes in the visual
regression suite.

The rule is compositor-global while installed: EVERY nitro window mapped while it exists,
including one the user launches, is routed to workspace 10 and made unfocusable — so install it
right before the smoke batch and reload immediately after; never leave it in place. Runtime
rules vanish on reload (only the file config survives), which is the drop mechanism;
`hyprctl configerrors` confirms clean. Workspace 10 is the slot the user's Super+0 keybind
shows: Omarchy's tiling.lua maps Super+0 → `hl.dsp.focus(workspace="10")` and the bar labels
that slot "0", so the agent's smoke windows are one Super+0 away without ever disturbing the
current view. Host specifics (Hyprland 0.56.2, Lua config):
`hyprctl keyword windowrule "workspace 10 silent, class:^nitro$"` FAILS here with
"keyword can't work with non-legacy parsers. Use eval." Hyprland 0.56.2 also has no workspace 0
— a rule requesting `"0 silent"` parses cleanly but the client is silently placed on workspace 1
and no workspace 0 is ever created (the first attempt hit exactly that), hence 10. The rule
matches the window class `nitro`; renaming the binary changes the class and would bypass it.

Cleanup is part of the run (2026-11-16 incident): a lingering routing rule put a user-launched
nitro on workspace 10/`0` unfocusable, where it could not be closed. Ad-hoc smokes must not
install a global rule at all — use `tools/visual/with-routing.sh -- command...`, which runs the
window directly and moves that exact pid to workspace 10 with the table-based Lua dispatcher
(`hl.dsp.window.move({ workspace = "10", follow = false, window = "pid:..." })`). The user's
windows, and any they launch meanwhile, can never match. The smoke window is visible/focused for
the moment between mapping and the dispatch; that is accepted. `tools/visual/regress.sh` still
uses the pinned-size rule (goldens need 1280x800) with a preflight that refuses while any nitro
window is open and `EXIT`/`INT`/`TERM`/`HUP` cleanup. After any manual batch, verify with
`hyprctl clients -j` that no class-`nitro` window sits on workspace 10; a window caught by an old
rule stays unfocusable even after the rule is dropped, so close it with
`hyprctl dispatch closewindow class:^nitro$` (only the smoke window, never the user's editor).

Device-loss fault injection for the editor binary (risk #5): `NITRO_FAULT_DEVICE_LOST=<frame>` fires
a real VK_ERROR_DEVICE_LOST on that frame; `NITRO_FAULT_DEVICE_LOST_SITE=fence|acquire|submit|present`
selects the call site (default submit); `NITRO_FAULT_DEVICE_LOST_REPEAT=<n>` repeats it (default 1).

Regenerate the committed SPIR-V blobs after editing `src/gpu/shaders/*.glsl`
(glslang 1.4.357; blobs are pinned artifacts — commit what you generate):

```sh
cd src/gpu/shaders
for s in quad.vert text.vert glyph.comp quad_text.frag quad_solid.frag mesh.vert mesh.frag image.frag; do
  glslangValidator -V --target-env vulkan1.3 -o $s.spv $s
done
```

Resource model (2026-09-06): **bindless via buffer device address**. The pipeline layout declares
zero descriptor sets; every buffer a shader reads arrives as a 64-bit address in the shared push
constant block (64 bytes: screen transform 0, output scale 16, then `outlines` 32, `jobs` 40,
`prepared` 48, `pixels` 56 — the same offsets the GLSL `PC` blocks declare, guarded by a test that reads the
member offsets out of the committed SPIR-V). Adding a GPU buffer means a field in
`vulkan.Resources` plus a member in the shader block; there is no set layout, pool size, descriptor
write, or per-frame bind to update. Buffers that need an address are allocated with
`storage_usage` (STORAGE_BUFFER | SHADER_DEVICE_ADDRESS), and every memory pool carries
`VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT` because pools are bump-shared. `bufferDeviceAddress` is a
hard device requirement — `chooseDevice` rejects a device without it, there is no descriptor
fallback. `run` reports `bindless=bda descriptor_sets=0 push_bytes=64 resources=N/4`; a
`resources` count below 4/4 means an address never reached the shaders.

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

## Program layer (`src/framework/`)

The graphics stack is reusable. A new program — tool, viewer, simulation, game — imports one file:

- `src/framework/root.zig` — public API: `Window`/`Event`, `Renderer`, `Batcher`, `Font`/`shape`,
  `Spring`, `pacing`, and `App`.
- `src/platform/sdl.zig` — generic SDL3 window: generic events, IME composition, clipboard, pointer
  capture, display sizes. It imports no editor types.
- `src/framework/app.zig` — `App.init` (window + renderer + font + per-frame arena + batcher),
  `begin()` (pump, resize/device-loss recovery, arena/batcher reset), `present(scene?)`, `pace()`.
- `src/framework/demo.zig` — `nitro demo`, the reference program.
- `src/reverse/ui.zig` — the RE program: same `App` loop, generic window events
  translated through `editor/input.zig`, with its own fixed sidebar/assembly view.
- `src/editor/keymap.zig` + `src/editor/input.zig` — the editor's own key table and window-event
  adapter. Editor policy stays here, never in `platform/`.

Rules for a new program:

1. Import `framework/root.zig`; never reach into `editor/`. The RE surface is
   the deliberate exception: it reuses `editor/picker.zig` and `editor/input.zig`
   so its M-q picker and C-o/C-u/M-o/M-u keys match the editor exactly.
2. Draw through `App.batcher` between `App.begin` and `App.present`; text is
   `shape.decode` + `shape.layoutRun` (see `demo.zig`). The per-frame arena is `app.arena`.
3. Give it a `run(allocator, io, options)` entry point and dispatch it from `main.zig`; keep
   program state outside the framework unless two programs share it.
4. Panes that reserve screen space declare a `ui.split.Split` (axis, minimums, automatic
   share, `resizable`, gap). Draw from `parts()` and route pointer gestures through
   `beginDrag`/`dragTo`/`endDrag`; a new pane gets mouse resizing from that declaration
   instead of a bespoke divider drag in the program loop.
5. `zig build test` covers it: `src/tests.zig` imports the framework root.

Mode tabs (2026-11-16): `src/framework/modes.zig` runs several whole programs in
one window. Each mode is a fiber (`src/framework/fiber.zig`, POSIX ucontext;
Linux-only) parked at the end of every frame, so inactive modes keep their full
state. The first mode transfers the window, renderer, and GPU sync objects to
the host; all modes borrow them and publish their font curve table, which the
host re-uploads on switch. A mode calls `try modes.park()` at the top of its frame loop (a no-op when
not hosted). A **Programs** menu at the window's top right lists every live
program and its shortcut: `Shift+Alt+E` returns to the most recently used
editor tab and `Shift+Alt+R` to the reverse-engineering one, spawning the
program in the active mode's current folder when it is not open. The editor's
M-x `editor-mode` / `reverse-mode` commands still spawn an additional tab.
Each tab's cwd is restored on switch, so a spawned tab starts where the other
program was and then diverges independently.
`src/modes_setup.zig` holds the two runners, clears demo/capture/script inputs
from spawned tabs, and inherits only a `--frames` budget so deterministic smokes
terminate. Extra RE tabs leave the single control socket to the first window.
Windows keeps the single-mode launch.
Closing one mode leaves the others alive. Native window close calls
`modes.requestQuit()`; each runner consumes `modes.takeQuitRequest()` through
its ordinary close handling and calls `modes.cancelQuit()` if shutdown is
canceled. Every runner unwinds before the host destroys the shared surface.
Background workers must use absolute paths: the process cwd changes on mode
switches, even while an inactive mode's workers are running.

## Repo layout

> Materialized through Phase 1; update as it grows.

```
nitro/
├── AGENTS.md          # this file
├── GOAL.md            # spec + roadmap
├── PROGRESS.md        # work log
├── DEPENDENCIES.md    # measured host deps + linker recipe
├── REVERSE_ENGINEERING.md # reverse-engineering prototype + live agent control contract
├── install_arch_dependencies.sh # provision an Arch host (pacman deps + pinned zig)
├── install_fedora_dependencies.sh # provision Fedora (DNF editor deps; existing Zig)
├── install_debian_dependencies.sh # provision Debian (APT editor deps; existing Zig)
├── build_windows.ps1  # checksum-verified Zig bootstrap + dependency-free Windows build
├── tools/             # install-system.sh, nitro-launcher.sh, installer/lifecycle tests, nitro.desktop; visual/language verification tools; reverse/ C/C++ fixture builder; manual bulk language installers
├── examples/          # experiment_lab.ipynb: native data inspection and persistent experimental comparisons
├── vendor/            # hash-pinned: Vulkan-Headers, SDL3 Windows devel/runtime, stb, Lua, tree-sitter + grammars
├── src/
│   ├── main.zig       # dispatch: default=reverse (branch), run, re, demo, stream, ghost, replay, graph, version
│   ├── core/          # headless harness: input queue → editor core → display list; SPSC primitive; math.zig (Vec3/Mat4/Camera)
│   ├── platform/      # generic SDL3 window: generic input events, IME composition, clipboard, pointer capture, display sizes
│   ├── framework/     # reusable program layer: root.zig public API, app.zig (window+renderer+batcher+font), pacing.zig, demo.zig
│   ├── gpu/           # comptime renderer seam; raw Vulkan + GLSL/SPIR-V on Linux, raw D3D12 + HLSL/DXIL on Windows
│   ├── buffer/        # persistent sum-tree rope + gap-buffer fuzz oracle
│   ├── text/          # stb_truetype outline extraction, identity shaper, line layout, default_font.zig (bundled TTF)
│   ├── ui/            # solid + analytic-glyph + document-image batcher (frozen 20-byte Vertex, scissor ops), mesh.zig (3D builder, frozen 20-byte Vertex), spring.zig, split.zig (mouse-resizable pane splits)
│   ├── editor/        # commands, state/run loop, staging, highlighting, ghost completions, crash-safe persistence,
│   │                  #   keymap.zig (SDL keys → harness events) + input.zig (window-event adapter),
│   │                  #   graph.zig (3D codebase view), modal.zig (vim), ui_preferences.zig (worker-persisted appearance), fuzzy.zig + picker.zig (M-q / M-x), palette.zig, tags.zig,
│   │                  #   file_tree.zig + file_tree_scan.zig + tree_style.zig + tree_context.zig (menu/desktop launches), terminal.zig + Linux PTY / Windows ConPTY transports,
│   │                  #   python_env.zig + python_tools.zig + python_modules.zig (worker-cached import candidates),
│   │                  #   go_tools.zig + go_tools_install.sh (shared setup/first-open Go toolbox),
│   │                  #   grammar_tools.zig + zig_grammar_install.sh (shared setup/first-open Zig grammar),
│   │                  #   python_indent.zig (literal/logical-statement context), c_indent.zig (C-family newline context), formatter.zig, document.zig + markdown_view.zig
│   │                  #   notebook.zig + notebook_cli.zig (loss-preserving percent codec/export), notebook_lsp.zig,
│   │                  #   notebook_session.zig + notebook_kernel.zig/.py + notebook_view.zig + notebook_png.c (kernel and native output cache),
│   │                  #   notebook_canvas.zig (bounded cell geometry, inline output, copy controls and spring presentation),
│   │                  #   notebook_lens.zig (compatibility parsing for previously saved data snapshots)
│   │                  #   session.zig (directory-keyed layouts, buffer identities and cursors)
│   ├── lsp/           # JSON-RPC client + lifecycle.zig (worker-owned process startup/teardown); transports shared with AI/Lisp clients. `setDocument`
│   │                  #   re-points a live client at another file: didClose, new uri/language, didOpen
│   ├── scheme/        # stateful Chez swank child, s-expression protocol, and worker-thread client
│   ├── clojure/       # stateful Babashka/Clojure evaluator script and worker-thread client
│   ├── reverse/       # RE project menu, symbol/assembly view, jump history, binutils worker,
│   │                  #   project registry, JSON-lines agent control socket, and real C/C++ fixtures,
│   │                  #   callgraph.zig (objdump call graph) + callview.zig (call-chain / value-trace canvas tab),
│   │                  #   dataflow.zig (static value traces: x86-64 decoder, taint passes, R/W flow graph),
│   │                  #   mirror.zig (live plain-file project mirror for agents)
│   └── ai/            # sidecar protocol + editor-side sidecar client (Phase 4)
└── sidecar/           # AI sidecar binary (Phase 4)
```
