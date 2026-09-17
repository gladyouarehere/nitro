# Extending nitro

Everything configurable lives in one Lua file:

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
editor.settings.tab_width = 4       -- 1..16 display columns; indentation uses literal tabs
editor.settings.text_sharpen = 0.4  -- 0..1; --text-sharpen on the command line wins
```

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
Scheme/Clojure commands. `commands` and `find` remain additional compatibility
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
  extensions = { ".py", ".pyi" },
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
| `grammar` | path to a tree-sitter grammar shared library, or `"builtin:c"` |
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
