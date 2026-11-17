# Extending nitro

User-authored configuration lives in one Lua file:

```
~/.config/nitro/init.lua          # your config; loaded at startup if present
~/.config/nitro/plugins/          # packages you `require("name")` from it
```

There is no vimrc, no `autocmd`, no `BufWritePost`. Five verbs cover the whole
surface: `editor.settings`, `editor.command`, `editor.bind`, `editor.on`, and
`editor.language`. Check what actually loaded with:

```sh
nitro extensions     # settings, commands, keys and languages, plus any config error
```

A config error never stops the editor from starting — it is printed and the
rest of the editor comes up with defaults.

## Settings

```lua
editor.settings.vim = true          -- modal editing on from the first frame
editor.settings.caret_blink = false -- keep the caret solid; avoids periodic redraws
editor.settings.line_numbers = true -- default on; M-x `toggle line numbers` overrides and is remembered
editor.settings.font_size = 18      -- 8..96 (default 20)
-- Optional custom TTF; the default is the bundled JetBrains Mono Nerd Font.
editor.settings.font_path = "/absolute/path/to/font.ttf"
editor.settings.tab_width = 4       -- 1..16 display columns; indentation uses literal tabs
editor.settings.text_sharpen = 0.4  -- 0..1; --text-sharpen on the command line wins
```

Drag Explorer's right edge, the terminal's top edge, or the AI pane's left edge
to resize that surface. An 8-pixel slate rail and brighter rounded center grip
mark each draggable edge; the invisible drag target extends 56 drawable pixels
to either side. Presses in this generous zone prioritize resizing over text selection.
Dragging preserves keyboard focus and text selection;
terminal and AI sizes are bounded to leave document space. The AI divider also
works while its prompt is open. Smaller windows temporarily clamp the displayed
size; growing the window restores the requested size.

Explorer shows one selection highlight: its keyboard/pointer selection while Explorer
has focus, otherwise the active document's file. Hover uses a quieter background;
the modified-file dot still tracks the open document independently.

Folder names open on a double-click within 250ms; slower repeated clicks only
expand/collapse them. Disclosure arrows always toggle. Right-click a file or
folder for **Delete (Trash)**, which moves it and any contents to the desktop
Trash on a worker, then refreshes Explorer. The displayed root cannot be deleted
from this menu. Linux requires `gio` and filesystem Trash support; Windows uses
the Recycle Bin. Failure leaves the item in place; there is no permanent-delete
fallback. Open buffers stay open with their text; saving one can recreate its file.

M-f toggles fullscreen for the focused editor or terminal pane. Press it again to
restore the workspace's previous surfaces and sizes. A fullscreen terminal keeps
the same shell and tab; M-f is an editor shortcut, not shell forward-word.
LSP explanations are prefixed `LSP:` and right-aligned inside the document pane,
including with Explorer or AI open. They never cover source text; narrow panes
truncate the explanation or hide it when no useful space remains. Unregistered
file types do not start a language server or inherit another file's diagnostics.

Interactive sessions automatically remember each workspace's pane font zoom,
shared chrome zoom, Explorer width/visibility, terminal height, AI pane width,
selected workspace and modal-mode toggle in `~/.config/nitro/ui.json` (`$XDG_CONFIG_HOME/nitro/ui.json`, or
`%APPDATA%/nitro/ui.json` on Windows). Saves are atomic and happen on a worker;
pending changes flush on normal exit. Nitro never rewrites `init.lua`.
Remembered zoom is relative to `font_size`, so changing that base retains your
pane proportions. Ctrl+0 resets the current pane to the configured base;
Ctrl+Shift+0 resets the workspace's fonts and chrome. A changed `vim` default
in `init.lua` supersedes the remembered toggle. An explicit `--vim` or `--zoom`
also takes precedence at launch. Tabs, status, Explorer, terminal, chat, pickers,
document/notebook previews and graph labels share the bundled face.
`--font PATH` overrides `font_path` for a launch. `--no-ui-state` ignores saved
UI preferences and disables their writes. `--ui-state PATH` selects a separate
profile. Deterministic `--frames` runs ignore UI preferences unless a profile is
explicitly selected. Unknown future or malformed profiles are reported and
left untouched while the editor opens with defaults.

C and C++ highlighting ships in the binary and needs no grammar installation.
Shared captures include preprocessor directives, macro definitions, enum and
boolean constants, storage classes, type qualifiers, alignment and generic
selection keywords, including modern C spellings such as `_Atomic` and `restrict`.
`.c` and `.h` use C; `.C`, `.H`, `.cc`, `.cpp`, `.cxx`, `.c++`, C++ headers,
`.cppm`, `.ixx`, `.ipp`, `.tpp` and `.inl` use C++. Uppercase suffixes such as
`.CPP` are recognized. Both use `clangd` for language services and
`clang-format` on Ctrl+S. M-x **format buffer** formats without saving and is
undoable. Clang-format discovers project style from the file's path; a missing
or failing formatter leaves source intact and reports the problem.

## Commands

A command is a name and a function. The name is what you type in the command
palette (`Alt+X`) or on the `:` line in modal mode.

```lua
editor.command("wrap in quotes", function(buffer)
  editor.replace(buffer.cursor, buffer.cursor, '""')
end)
```

The function receives one table:

| field | meaning |
|---|---|
| `buffer.text` | the whole document as a string |
| `buffer.cursor` | cursor position, in bytes from the start |
| `buffer.path` | the open file's path, or `""` for an unsaved buffer |

and may ask the editor to do any of:

| call | effect |
|---|---|
| `editor.insert(text)` | insert at the cursor |
| `editor.replace(start, finish, text)` | replace a byte range |
| `editor.notify(text)` | put a message in the status bar |
| `editor.run(name)` | run a built-in command (below) |

Each edit goes through the same command layer the editor's own keys use, so
`Ctrl+Z` undoes it. Byte offsets must land on UTF-8 character boundaries; one
that does not is refused with a message instead of corrupting the document.

Commands run under an instruction budget. A command that loops forever is
stopped and reported rather than freezing the editor.

Every built-in name shown by M-x can be passed unchanged to both `editor.run`
and `editor.bind`. This includes surface commands such as `quit`, pane and
workspace operations, file-tree creation, shell-command history, and the
Scheme/Clojure commands and the notebook commands below. `commands` and `find` remain additional compatibility
names for opening those two surfaces.

`editor-mode` and `reverse-mode` open another live program tab (editor or
reverse-engineering surface) in the current folder, without closing the current
one. **Programs** selects the most recently used Editor or Reverse instance
(`Shift+Alt+E` / `Shift+Alt+R`); selecting the program already in front opens
another instance. **Running** selects a specific live instance. Tabs keep
their own working folder after the first switch. Closing a program leaves
the others alive. Closing the native window asks every program to close,
including unsaved-editor prompts; Escape cancels that shutdown. This is
Linux-only; other platforms keep the single-mode launch.

## Keys

Ctrl+C / Ctrl+Shift+C copy the document selection; Ctrl+V / Ctrl+Shift+V paste literal
system clipboard text in both modal and non-modal editing. Vim y/yy/Y and yank motions,
including visual/block yanks, share this clipboard; deletes/changes also publish their
unnamed-register text. Vim p/P read the current clipboard rather than a stale internal
register. Local linewise yanks keep their type; external text ending in a newline pastes
linewise. In visual/visual-line mode, p/P replace the highlighted range with the literal
clipboard text; in visual-block mode, they replace each selected row. Replacement is
one undo step and keeps the clipboard intact. Empty clipboard text is a no-op.
Ctrl+Alt+V enters visual-block selection.
Terminal Ctrl+C remains a shell interrupt; both paste shortcuts work in the focused terminal.
The compact `Terminal  M-m` tab sits above the terminal divider; click it or press M-m
to show/hide the terminal. It remains above the status bar when hidden, is not drawn in
pane fullscreen, and shell output starts directly below the divider.

```lua
editor.bind("Ctrl+Alt+W", "wrap in quotes")
editor.bind("Ctrl+Alt+B", "open buffers")
editor.bind("Ctrl+Alt+K", "wrap in quotes", { mode = "normal" })
editor.bind("g", "lsp goto definition", { language = "go", vim_mode = "normal" })
editor.bind("Ctrl+.", "scheme expand form", { language = "scheme" })
```

Modifiers are `Ctrl`, `Alt`/`Meta`, and `Shift` in any order and any case; the
key is any name SDL knows (`W`, `F5`, `Left`, `Space`). Unmodified keys are
allowed. When a printable key matches a binding, Nitro consumes the associated
text-input event too, so a normal-mode `g` binding runs once rather than also
being interpreted as typed text. Scope bare printable bindings carefully if
you still want those keys to insert text elsewhere.

Bindings have two independent scopes:

- `vim_mode` is `"any"` (the default), `"normal"`, `"insert"`, `"visual"`,
  `"visual_line"`, `"visual_block"`, or `"command_line"`. The API-v1 `mode`
  spelling remains an alias for `vim_mode`.
- `language` is `"any"` (the default) or any name registered through
  `editor.language`, such as `"python"`, `"go"`, `"scheme"`, or `"clojure"`;
  `"plain_text"` covers files no registered language claims.

Omitting both scopes—or spelling either one `"general"`—makes that dimension
global. Scopes compose, so one binding may be specific to Scheme normal mode.
The most specific matching binding wins; later declarations win ties, letting
user config override packages without a general binding masking a language
binding.

A bind that cannot work is named on startup and by `nitro extensions`—an
unknown key, Vim state, language, or command nothing defines.

## Events

```lua
editor.on("file_saved", function(buffer)
  editor.notify("saved " .. buffer.path)
end)
```

`file_opened` and `file_saved` exist today; a handler receives the same
`buffer` table a command does and may make the same edits.

## Languages

Tab and indentation commands insert literal tab characters. Changing `tab_width`
changes their displayed width, not file contents. Python converts existing leading
space indentation to tabs in a separate undoable transaction when editing starts;
save-time Python formatting also emits tab indentation. Spaces inside strings are
preserved. Python's parser indentation rules are independent of the display width. C/C++
Enter and Vim `o`/`O` preserve the current line's exact whitespace; opening a
brace block adds one tab. Save and `format buffer` use clang-format with literal
tabs for indentation and `IndentWidth`/`TabWidth` set to the active language's
`tab_width` (global fallback: 4). These three indentation options override
`.clang-format`; its other options, including brace style and wrapping, remain
inherited. This keeps typing and formatting at the same visible width.

A language entry says which files it claims, which language server runs for
them, and which grammar highlights them. Later declarations win, so redeclaring
a name from your config replaces the shipped default.

```lua
editor.language("python", {
  extensions = { ".py", ".pyi", ".ipynb" },
  server = { "pyright-langserver", "--stdio" },
  tab_width = 4, -- optional language override of editor.settings.tab_width
})

editor.language("ruby", {
  extensions = { ".rb" },
  server = { "ruby-lsp" },
  grammar = "/home/me/.local/lib/libtree-sitter-ruby.so",
  symbol = "tree_sitter_ruby",
  highlights_file = "/home/me/.local/share/tree-sitter/ruby/highlights.scm",
  -- `highlights = [[ ... ]]` may be used instead of a file.
})
```

| field | meaning |
|---|---|
| `extensions` | file suffixes this language claims |
| `tab_width` | 1..16 display columns per tab; defaults to `editor.settings.tab_width` (4) |
| `server` | the language server argv; omit for no server |
| `grammar` | path to a tree-sitter grammar shared library, or `"builtin:c"`, `"builtin:cpp"`, `"builtin:python"`, `"builtin:scheme"`, `"builtin:clojure"` |
| `symbol` | the grammar's entry point, e.g. `tree_sitter_ruby` |
| `highlights` | an inline tree-sitter highlight query for that grammar |
| `highlights_file` | path to a tree-sitter highlight query; inline `highlights` wins |

Standard capture families map to nitro's palette, including qualified captures
such as `@keyword.return`, `@type.builtin`, and `@function.method.call`.
`@comment`, `@string`, `@number`, `@constant`, `@type`, and `@function` are
supported; unknown captures stay plain text.

Twenty languages ship configured (`nitro extensions` lists them). C, Python,
Scheme, and Clojure highlighting is built in. Bash, JavaScript/JSX, Lua,
Markdown, and Rust use managed tree-sitter grammars built with the language;
system grammar packages are accepted when present.
The provisioner installs only generic build/install prerequisites (a C compiler,
make, curl, tar/xz, Node/npm). The first open of a language runs a check on a
worker and presents a centered **Yes / No / Never** prompt:

```text
Install Python support ?   [ Yes ] [ No ] [ Never ]
```

**Yes** installs just that language into `$XDG_DATA_HOME/nitro`; **No** skips it
for this session; **Never** is remembered in
`nitro/language-support/declined` and stops asking across sessions. The same
install is available on demand through `M-x install language support`: with a
typed file open it installs that file's language; with no typed file it opens a
fuzzy picker over every language in the shipped catalog. Scripted `--frames`
runs never show the automatic prompt, so captures stay deterministic.

A missing grammar is non-fatal: the language server still runs and the file
remains editable as plain text. A missing server is not an error either: the
editor names which one it wanted and keeps editing without it.

## Language servers

nitro looks for a server in `~/.local/share/nitro/lsp/node_modules/.bin` first,
then on `PATH`. Accepting a first-open prompt installs the pinned Node-based set
(Python, TypeScript, JavaScript, JSON, HTML, CSS/SCSS/Less, YAML, Bash) or the
distro-backed pieces the language needs. To install the whole Node bundle
manually:

```sh
./tools/lsp/install.sh
```

Compiler-backed servers come from your distribution: `clang` (C/C++), `zls`,
`rust-analyzer`, `gopls`, `lua-language-server`, and `shellcheck` for bash
diagnostics.

On Linux, the first Go file offers to install the Go toolbox; **Yes** starts the
same worker installer. Arch and Fedora setup no longer install it. Missing Go itself
is installed from a SHA-256-verified official archive; an existing toolchain
and existing commands are retained. Go includes `gofmt`, `go doc`, `go test`,
`go vet`, profiling/coverage and compiler/linker tools. The additional bundle
contains 24 pinned tools:

- Language/docs: `gopls`, `godoc`, `pkgsite`.
- Formatting: `goimports`, `gofumpt`.
- Debugging/analysis: `dlv`, `staticcheck`, `govulncheck`, `callgraph`, `deadcode`, `gotype`.
- Tests/benchmarks: `gotests`, `gotestsum`, `benchstat`, `stress`.
- Generation/development: `gomodifytags`, `impl`, `goplay`, `stringer`, `gonew`, `goyacc`, `bundle`, `fiximports`, `air`.

`godoc` uses its last upstream deprecated release; `pkgsite` is included for
current browser documentation. Installing these commands does not add editor
debugging/testing UI. Nitro starts gopls as soon as it is ready, while the
remaining tools continue installing. Switching files never applies a completed
Go startup to another language, and closing the editor cancels installation.
Custom Go server commands are left under extension control.

Managed commands live in `${XDG_DATA_HOME:-~/.local/share}/nitro/go/bin` and
missing user commands are linked into `${XDG_BIN_HOME:-~/.local/bin}`. Nitro
resolves gopls and its Go compiler directly, so a GUI launcher needs no PATH
changes. Install failures retain working tools and report details in
`nitro/go/install.log` under that data directory; M-x `lsp restart` retries.
For manual installation or an offline availability check:

```sh
./tools/go/install.sh
./tools/go/install.sh --check
```

Babashka and Chez Scheme are installed on first Scheme/Clojure use (after the
prompt) as hash-verified releases under `~/.local/share/nitro/languages`; Nitro
resolves that managed directory before `PATH`, including for raw REPL terminal
tabs. Reinstall only those runtimes with `./tools/languages/install.sh`.

Every configured server is checked against a real fixture — spawn, initialize,
open, a real diagnostic or hover, then teardown — by:

```sh
./tools/lsp/test.sh              # servers that are installed; the rest report SKIP
./tools/lsp/test.sh --download   # install the pinned Node set into tools/lsp first
./tools/lsp/test.sh --strict     # a missing server is a failure, for CI
```

## Python notebooks

Open `.ipynb` directly into the native notebook canvas. Code, Markdown and raw
cells have their own cards; markers and preservation data stay hidden. Each code
cell has a clickable run control, execution count and state. The toolbar offers
Run all, Stop, Restart, + Code, + Text and Clear, and wraps on narrow panes.
Outputs and PNG plots stay directly beneath the cell that produced them. Cell
selection, execution activity and newly completed text outputs use critically
damped springs; output animation does not change the document's layout.

Markdown renders headings, lists, emphasis, tables and code using the native
Markdown renderer. Click its body or Edit to edit, and Done or Ctrl+Enter to
render again. New text cells open ready to type. Ordinary arrows skip hidden
cell boundaries; Backspace/Delete cannot erase them from a cell's source edge.
Mouse placement, dragging, selection, diagnostics, IME and completion placement
share the canvas's source-row coordinates. Source/output/undo remain ordinary
buffer transactions, and explicit save still writes notebook JSON.

Code cells show their own text results, errors and plots directly under the source.
Click the copy icon in a text output to copy the complete preview; the icon turns
green when copying succeeds. Existing experimental metadata remains preserved
through save/export, without adding controls or inspection panels to the canvas.

Python exports and cell-marked `.py` buffers use the percent-cell source format:

```python
# %%
values = [1, 2, 3]

# %% [markdown]
# # Analysis
# Markdown stays a separate notebook cell.

# %%
sum(values)
```

`# %% [raw]` represents a raw cell. Notebook exports add stable marker identities
and a versioned comment footer containing the preservation data. **Keep both.**
The footer is hidden in Nitro's document surface; it makes the `.py` file
self-contained, without a sidecar. Converting back preserves notebook/cell metadata,
IDs, attachments, execution counts, rich output bundles, unknown JSON fields, and
unchanged source line endings. Reordering identified cells retains their metadata.
Python string contents remain unchanged, including multiline strings containing
cell-like comments. Marker identities are opaque; do not rename them by hand.
Editing code clears that cell's old outputs/count; unrelated cells keep theirs.
JSON formatting is not preserved byte-for-byte.

```sh
nitro notebook convert analysis.ipynb analysis.py
nitro notebook convert analysis.py restored.ipynb
```

Destinations must not exist; exports fail rather than overwrite them. These commands
need no Jupyter installation and never execute code. In M-x, `notebook export python`
and `notebook export ipynb` export the **current unsaved buffer** to the sibling
filename, also without replacing an existing file.
Headless conversion accepts notebooks up to 16 MiB and Python projections up to
64 MiB, including their self-contained preservation footer.
For an empty notebook, use M-x `notebook insert code cell` to create the first
editable body before typing.

Execution requires `ipykernel` and `jupyter_client` in the selected Python environment:

```sh
.venv/bin/python -m pip install ipykernel jupyter_client
NITRO_PYTHON=.venv/bin/python nitro analysis.ipynb
```

Use an absolute `NITRO_PYTHON` path when launching a file outside the current
directory. Without an override, Nitro selects the startup project's `.venv`/`venv`
or global interpreter. Built-in Pyright receives the same selected interpreter,
so notebook imports resolve against the execution environment. Matplotlib and
other analysis libraries remain project dependencies. Missing execution dependencies
produce an interpreter-specific remedy; Nitro does not install them automatically.

| Command | Behavior |
|---|---|
| `notebook run cell` | Ctrl+Enter; run the current code cell without moving |
| `notebook run cell and advance` | Shift+Enter; run and select the next cell, creating one at the end |
| `notebook run all` | Execute code cells in source order; skip Markdown/raw and stop at the first error |
| `notebook interrupt` | Interrupt active execution and stop run-all |
| `notebook restart kernel` | Start a fresh namespace and reject old-session replies |
| `notebook next cell` / `notebook previous cell` | Move between cell sources |
| `notebook insert code cell` / `notebook insert markdown cell` | Insert an undoable cell boundary |
| `notebook clear outputs` | Clear all cell outputs/counts in one undoable transaction |

All names work with `editor.run` and `editor.bind`. Enter shortcuts are scoped to a
focused Python/notebook document; they do not intercept terminal or picker input.
Markdown/raw cells do not execute neighboring code when run individually.

The notebook canvas shows multiline stdout/stderr, tracebacks, text results and
PNG plots inline, sharing the document's hover scrolling. Each text output has a
copy icon that copies its complete displayed text and turns green on success.
A cell's final top-level expression displays its value without an unused-expression
warning. Notebook output contains only the cell's own results; running a cell does
not inspect or capture unrelated variables. Cell-marked `.py`
buffers retain their source view and independently scrolling output pane. HTML and
JavaScript remain inert; their MIME bundles still round-trip. Preview limits do not
truncate saved outputs: text previews cap at 1 MiB/16,384 rows, and combined plots
must fit the renderer's 16 MiB bitmap. Over-limit previews show a warning.
The kernel limits output to 4 MiB/4096 items per cell and reports/interrupts overflows.
The native canvas has fixed storage for 4096 cells and reports overflow; export
Python to inspect larger notebooks. Rich Markdown layout and output decoding run
on the worker. During an AI staged/ghost presentation the existing source view
renders the proposal, then the notebook canvas returns.

One persistent kernel belongs to the **active buffer**. Switching buffers stops it;
returning retains source, outputs and undo history, but execution starts a fresh
namespace. Opening a notebook never runs its cells. Late replies after a source edit,
buffer switch or restart cannot overwrite newer work. Completed outputs and clear
operations are undoable. Explicit save writes notebook JSON through the existing
WAL/checkpoint protocol; unsaved work is not autosaved.

Cell-marked files skip whole-file format-on-save to preserve boundaries and exact
sources. Python tooling uses a position-compatible mirror for Jupyter magic/shell
lines and omits preservation payloads. Real Python errors remain visible. Files with
IPython magics retain IPython syntax in their `.py` representation; execute those
cells in the kernel rather than assuming every notebook is a standalone Python script.


## Buffers

Opening a file keeps the one you left: its text, cursor, undo history and
unsaved changes stay in memory. `Ctrl+Shift+B` (or `:buffers`, `:bn`, `:bp`)
lists them, `[+]` marking the modified ones. Quitting with any buffer modified
asks once before discarding.

## Files that change underneath you

The buffer follows the file. When anything outside the session writes it —
another nitro, an agent or LLM tool, a formatter, `git checkout` — nitro picks
the new content up within about 250ms and shows it, with no prompt and no
question. A prompt there would interrupt you about a change you arranged.

It is not destructive: the reload goes through the same command layer as your
own edits, as one transaction. `Ctrl+Z` puts your version back, and `Ctrl+Z`
again continues into your earlier history as usual. Buffers in the background
adopt their file the moment you switch to them.

Nitro's own saves are not external changes, and a staged or reviewed AI edit
pauses the follow until it is accepted or dismissed — adopting underneath it
would rebase hunks onto text they were never computed against.

A file another nitro session already has open still opens — reading it is safe;
only the write-ahead save protocol needs the file's lock. That buffer is marked
`[read-only: open elsewhere]` in the status bar and in the buffer list, and a
save attempt says so instead of writing. Closing the other session releases the
lock, but this one keeps its read-only view until nitro is restarted.

## Safety

Only `~/.config/nitro` is read. A project directory never loads code, so
opening someone else's repository cannot run their editor config.
