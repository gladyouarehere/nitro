# Replace the empty-folder sentence

## Requirement

Replace the ugly, clipped "this folder is empty" message in the side file tree with a compact visual indication. Keep loading distinct from empty.

## Existing interrupted implementation

- `src/editor/tree_style.zig`: new `emptyFolder` outline silhouette.
- `src/editor/run.zig`: empty list drawing uses a muted folder outline and short centered `Empty` caption, constrained by sidebar width and remaining height.
- VisualFix inspected the code without editing: list scissor is retained; `empty_em` shrinks with available space; loading still has its separate `Loading files…` branch.

## Remaining work

1. Read the current implementation, preserving the existing style instead of creating another widget convention.
2. Exercise an actually empty directory in the native Sway UI.
3. Capture ordinary, narrow, short, and enlarged-font sidebars. Confirm the glyph/caption stay within the list region and do not cover header/footer/creation controls.
4. Confirm loading never shows the empty-folder state prematurely.
5. Correct only demonstrated layout/clipping problems. Keep rendering allocation-free on the steady frame path.

## Acceptance

No long empty-folder sentence; compact muted visual clearly indicates empty; nothing is cut off; loading remains distinguishable. Inspect captures, not just build success.

## Verification assets

`/tmp/nitro-ui-fixtures/empty`, `/tmp/nitro-ui-smoke.py`, `/tmp/nitro-ui-empty.png`. A tiled Sway window may ignore `--window`; use PID-scoped sizing for boundary captures, never a global Nitro rule that moves the user's windows.
