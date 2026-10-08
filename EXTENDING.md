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
editor.settings.font_size = 18      -- 8..96 (default 20)
-- Optional custom TTF; the default is the bundled JetBrains Mono Nerd Font.
editor.settings.font_path = "/absolute/path/to/font.ttf"
editor.settings.tab_width = 4       -- 1..16 display columns; indentation uses literal tabs
editor.settings.text_sharpen = 0.4  -- 0..1; --text-sharpen on the command line wins
```

Interactive sessions automatically remember each workspace's pane font zoom,
shared chrome zoom, Explorer width/visibility, selected workspace and modal-mode
toggle in `~/.config/nitro/ui.json` (`$XDG_CONFIG_HOME/nitro/ui.json`, or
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

## Keys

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
preserved. Python's parser indentation rules are independent of the display width.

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
Markdown, and Rust use distro tree-sitter grammars and version-matched queries.
The normal Arch/CachyOS provisioner installs the complete shipped language set:

```sh
./install_arch_packages.sh
```

Missing grammar packages are non-fatal: the language server still runs and the
file remains editable as plain text.

A missing server is not an error: the editor says which one it wanted and keeps
editing without it.

## Language servers

nitro looks for a server in `~/.local/share/nitro/lsp/node_modules/.bin` first,
then on `PATH`. The normal provisioner installs the pinned Node-based set
(Python, TypeScript, JavaScript, JSON, HTML, CSS/SCSS/Less, YAML, Bash) and the
distro-backed servers and formatters. To reinstall only the Node bundle:

```sh
./tools/lsp/install.sh
```

Compiler-backed servers come from your distribution: `clang` (C/C++), `zls`,
`rust-analyzer`, `gopls`, `lua-language-server`, and `shellcheck` for bash
diagnostics.

Babashka and Chez Scheme are installed as hash-verified releases under
`~/.local/share/nitro/languages`; Nitro resolves that managed directory before
`PATH`, including for raw REPL terminal tabs. Reinstall only those runtimes with
`./tools/languages/install.sh`.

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

Each code cell also has an experiment row. **Run through** executes the code
prefix through that cell, skipping text cells and stopping on error; later cells
stay untouched. It uses the current kernel namespace. Restart first when an
experiment needs a clean namespace.

**Pin baseline** remembers the current source, outputs, data snapshot and elapsed
time in that cell's notebook metadata. Change the code and run again to compare
current and pinned text/plots side by side; narrow panes stack the comparison.
Changed text rows are highlighted, and scalar values in Data Lens show numeric
deltas against the pin. **Update pin** explicitly replaces it; **Unpin** removes
it. **Restore source** restores the pinned code and clears current outputs without
executing or rolling back kernel memory. Pinning, clearing and source restoration
are undoable and survive explicit save/reopen and self-contained Python export.
Ordinary source edits and Clear outputs retain the pin and clear the current
execution count, timing and source-provenance stamp.

Successful runs capture a **Data Lens** of the kernel namespace without requiring
`print`, `head` or `describe` in the cell. Expand the mint-colored section and
select an object to see its type/shape, column schema, sampled null/nonfinite
counts, min/mean/max, native histograms and preview rows. Supported values are
integer/float/boolean/text scalars, lists/tuples/dictionaries, exact NumPy arrays and pandas
DataFrames/Series; custom objects and subclasses are skipped without calling their
representations. Optional analysis libraries are inspected only when already
loaded. The snapshot records the namespace after that cell's run, including
variables created by earlier cells; it is not a continuously updated watch.
Inspection failure leaves cell execution usable.
Obvious credential-named variables, mapping keys and table columns (such as
passwords, API keys and access tokens) show `[redacted]` before snapshot
serialization. This filter uses names; explicit cell outputs keep ordinary
notebook behavior.
Open `examples/experiment_lab.ipynb` for a saved, executable walkthrough of
scalar comparison, source restoration and DataFrame inspection.

Lens previews are bounded to 24 objects, six columns, the first 1024 values per
column, five preview rows and 64 KiB of JSON. Statistics describe that sample;
the UI shows the sampled/total size. Sampling checks a 75ms deadline between
objects, with omitted objects reported. Saved snapshots render without starting
Python. Lens parsing and baseline image decoding run on the notebook worker.
The **Recorded** label includes kernel/transport/inspection elapsed time;
**Upstream edited** means an earlier code source differs from the prefix recorded
at execution. This source provenance does not infer Python dependencies or
guarantee that mutable kernel state, external data or random inputs are unchanged.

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
| `notebook run through cell` | Execute the code prefix through the selected cell; leave later cells untouched |
| `notebook inspect data` | Toggle the selected cell's saved Data Lens in the native `.ipynb` canvas |
| `notebook pin baseline` / `notebook clear baseline` | Store or remove a persistent experimental comparison |
| `notebook restore baseline source` | Restore pinned code, clear current outputs, retain the pin; never execute |
| `notebook interrupt` | Interrupt active execution and stop run-all |
| `notebook restart kernel` | Start a fresh namespace and reject old-session replies |
| `notebook next cell` / `notebook previous cell` | Move between cell sources |
| `notebook insert code cell` / `notebook insert markdown cell` | Insert an undoable cell boundary |
| `notebook clear outputs` | Clear all cell outputs/counts in one undoable transaction |

All names work with `editor.run` and `editor.bind`. Enter shortcuts are scoped to a
focused Python/notebook document; they do not intercept terminal or picker input.
Markdown/raw cells do not execute neighboring code when run individually.

The notebook canvas shows multiline stdout/stderr, tracebacks, text results and
PNG plots inline, sharing the document's hover scrolling. Cell-marked `.py`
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
