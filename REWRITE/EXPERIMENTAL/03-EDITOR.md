# EXPERIMENTAL 03: the editor during and after the experiment

**Short version:** the editor is not part of this experiment. It needs no `experimental`
branch. It follows the main plan's Phase A (E-A1…E-A9) on nitroedit `main`, in Zig, on
the Zig nitrostack, whenever the user wants that.

## During the experiment

- **nitroedit stays in Zig.** None of the experiment's ideas require changing it. The
  editor's hot paths (rope, typing, streaming AI edits, highlighting) benefit least from
  a live Lisp image, and its scripting already exists as Lua (`EXTENDING.md`).
- **Main plan Phase B is paused (D18).** No widget rounds are built in Zig while the C
  stack might replace them.
- The editor keeps its own copy of the Zig rendering path on `main` (via the Zig
  nitrostack) until a decision is made.

## If the C stack wins (decided at L-11, or earlier for the stack alone after C-9)

The editor moves onto `libnitrostack` through Zig's native C interop. Zig translates
`include/nitrostack.h` with `addTranslateC`, the same mechanism nitro already uses for
SDL, Lua and tree-sitter. Rough order, each step a goal of its own:

1. nitroedit links `../nitrostack/build/libnitrostack.a`; `NITROSTACK_REV` then pins the
   `experimental` (later `main`) commit of the C stack.
2. Replace the renderer, batcher and text calls (the 58 relative import sites in
   `../05-MANIFEST.md` §9a) with the C API.
3. Adopt the C widgets round by round, using the main plan's Phase B tables in
   `../03-NITROEDIT.md` (W-0.E … W-10.E), which name the editor code each widget
   replaces.
4. Delete the Zig rendering code. Compare against the editor baseline (`../README.md`):
   - replay/stream/morph hashes stay identical;
   - goldens change only where `../04-WIDGETS.md` predicts;
   - no visible slowdown (D16).
5. Phase C (editor loop on the stack's app object, `run.zig` decomposition) follows as
   planned.

## If the C stack does not win

Unpause the main plan's Phase B and build the widgets in Zig, as `../01-NITROSTACK.md`
describes.

## A possible later idea (not planned)

If the Lisp reverse program proves the "verbs as the API" model, the editor could expose
its M-x command table the same way over a restricted socket. That would not mean
rewriting the editor in Lisp: the editor's palette commands are already a single named
table (`src/editor/palette.zig`), which is the same shape as X15's verbs. Write a separate
plan if the user wants this.
