# 04 — Widgets: one behaviour per component

This is the canonical behaviour each stack widget implements in Phase B (D10), with the
evidence it was derived from. "Today" citations are `file:line` at SOURCE `0b1bfc48`.
Before implementing a round, re-check every citation (M1). If one is wrong, fix it here
first.

**How to read each section:**
- **Today, editor / Today, RE:** what the code does now.
- **Canonical:** what the stack widget does, for every app. Each row becomes a headless
  test.
- **Changes vs today:** what users of each app will notice. This list is complete. Any
  other behaviour change is a bug.
- **Decide while implementing:** details this plan does not fix. The implementing agent
  decides them by the principles in §0, then records each decision in nitrostack
  `GOAL.md` under "Widget decisions", with the reason.

The reason for this document: today the picker, the tree and the menus are models without
interaction (`editor/picker.zig` lines 1–7: "drawing, key bindings, what an accepted entry
does … belongs to the runner"). Each program rebuilt the interaction differently.

---

## §0. Global conventions (W-0)

### Principles for every open detail

1. Pick the behaviour users of mainstream desktop tools expect (VS Code, file managers),
   unless an app already chose otherwise on purpose and documented why. Documented choices
   win; check nitro `AGENTS.md` and `PROGRESS.md` for the reason.
2. Never make a destructive action easier than it is today.
3. Motion uses critically damped springs (D16 practice). Nothing jumps except on a
   document switch (nitro AGENTS 536: "Switching documents … presents the new caret
   and scroll position instantly").
4. Hover never changes data. It may change highlight only.
5. One timing constant per concept, defined once in the stack.

### Event routing

1. An open overlay (menu, dialog, picker) gets every event first and consumes them all
   while open. Outside clicks close it and are consumed. Both apps already do this
   (editor `run.zig` 7091–7125; RE `ui.zig` 3255–3261).
2. Next, the focused widget handles the event.
3. Unconsumed events go to the app's command keymap: M-x, vim, RE single-letter commands.
4. The wheel goes to the widget under the pointer, without changing focus (nitro AGENTS
   347). Both apps agree.

### Navigation key table (all list-like widgets)

| Key | Action |
|---|---|
| Up / Ctrl+P | previous item (clamps at the first; no wrap, except menus: §6) |
| Down / Ctrl+N | next item (clamps; menus wrap) |
| Page Up / Page Down | one visible page |
| Home / End | first / last item (in text fields: line start / end) |
| Enter | accept or activate |
| Escape | cancel / close / clear query (widget-specific, see sections) |
| Tab | accept in menus and dialogs; "complete into query" in pickers that enable it (§3) |

Evidence: the editor picker maps Up, Ctrl+P (`terminal_control 16`), Down and Ctrl+N (14)
(`run.zig` 7497–7501); the RE picker does the same (`ui.zig` 3130–3135); `Picker.move`
clamps (`picker.zig` 161–171).

### Double-click (one rule, used by every widget)

A press is a double-click when:
- it is a second press of the same button,
- within **400 ms** of the first,
- and within **4 logical px** of the first.

The platform's click count is **ignored** in both directions.

| Today | Rule |
|---|---|
| editor document | SDL count ≥ 2, **or** ≤ 400 ms and ≤ 4 px (`run.zig` 1725–1729) |
| editor Explorer, directory row | SDL count == 2 **and** ≤ 250 ms; a test says SDL reported slow clicks as doubles (`run.zig` 1258–1266, 9149) |
| editor Explorer, file row | SDL count ≥ 2 (`run.zig` 9159: `tree_preview_open = mouse.clicks < 2`) |
| RE call canvas, picker | SDL count ≥ 2 (`ui.zig` 1766, 3161) |

- **Why this rule:** it meets the editor document's measured 400 ms / 4 px (AGENTS 347) and
  the Explorer's complaint about SDL over-reporting (`run.zig` 1262). It also removes three
  different rules inside one program.
- **Changes vs today:**
  - Explorer directory: 250 → 400 ms.
  - Explorer file and the RE surfaces: SDL's count alone no longer counts, and a quick
    second press counts even when SDL reports 1.
  - Editor document: a slow double reported by SDL no longer counts.

### Hover settle

There is one constant: **350 ms**. It is the same today in both apps (editor `run.zig` 1370
`hover_delay_ns`; RE `ui.zig` 101 `hover_delay_s = 0.35`). Move it to the stack. No change.

### Wheel

The wheel uses fractional accumulation with a remainder, and scroll springs (editor
`surface_scroll.zig` `listWheel`, `tuneWheelSpring`; AGENTS 347 "preserving
fractional-pixel motion").

**Changes vs today:** RE lists scroll in integer steps of 3 rows with no spring
(`ui.zig` 3163–3177, 2205–2226). They become smooth.

### Zoom

- Steps are ×1.125 per notch, rounded, with at least ±1 px per step, clamped to 8–96 px.
- Ctrl+= / Ctrl+− / Ctrl+0 apply to the focused pane; the Shift variants apply to every
  pane and the chrome; Ctrl+wheel zooms.

The step function is a copy today: editor `run.zig` 4445–4458 uses `f32`, RE `ui.zig`
118–127 uses `u32`. The values are identical. Move one implementation to the stack. **No
behaviour change.** App-specific zoom keys, such as RE's bare `=`/`-`, stay app commands.

### Theme (initial token values)

The canonical palette is the **editor's**. It covers the larger surface and has 8 committed
goldens (`tools/visual/golden/`).

| Token | Value (sRGB) | Editor source | RE today |
|---|---|---|---|
| `background` (sidebar, chrome) | 23,27,35 | `tree_style.zig` 6 | `ui.zig` 64 `0x10,0x13,0x19` |
| `surface` | 32,38,49 | `tree_style.zig` 7 | `panel_color` `0x17,0x1c,0x25` (ui.zig 66) |
| `border` | 44,52,65 | `tree_style.zig` 8 | — |
| `text` | 0xD8,0xD8,0xDC | `run.zig` 1301 | `0xd8,0xde,0xe8` (ui.zig 68) |
| `text_muted` | 135,148,166 | `tree_style.zig` 9 | `0x7d,0x88,0x96` (ui.zig 69) |
| `accent` | 143,180,246 | `tree_style.zig` 10 | `0x7a,0xb8,0xf0` (ui.zig 70) |
| `selection` | 43,58,81 | `tree_style.zig` 11 | — |
| `hover` | 34,42,55 | `tree_style.zig` 12 | — |
| `caret` | 0xE8,0xE8,0xEC | `run.zig` 1302 | — |
| `focus` (pane ring, D19) | `0x6a,0x78,0x8c` at alpha `0x70`, 2 px, 9 px padding | today a 1.5 px `103,145,207` outline on Explorer (`tree_style.zig` 22) | `ui.zig` 99, ring drawn at 5301–5316 (this is the canonical style) |
| `field_focus` (text field being edited) | 103,145,207, 1.5 px outline | `tree_style.zig` 22 (connection prompt input) | — |
| document clear | linear 0.07, 0.07, 0.09 | `run.zig` 14042 | — |
| toolbar, connection, `create_accent`, `docker_accent` | as `tree_style.zig` 13–24 | | — |
| syntax tokens | editor `tokenColor` (`run.zig` 1883) | | RE `codeColor` (`ui.zig` 5735) has its own keyword, type, number and string colours |

**Changes vs today:** the RE surface takes the editor palette, including the syntax
colours for its Ghidra C pane. The editor does not change.

### Focus (D19: focus follows the pointer between panes)

One keyboard owner per window. Only the owner draws focus chrome: the pane ring, a caret,
the IME target. The policy is an internal constant of the stack's focus manager, not an
app option: two policies would recreate the drift.

| Situation | Rule |
|---|---|
| Pointer **moves** into a pane | that pane becomes the keyboard target and draws the pane ring |
| Pointer stands still while content scrolls or changes under it | no focus change (focus follows motion only; RE today: `ui.zig` 3247 sets focus in the motion handler) |
| Pane-targeted key (pane commands, navigation, scrolling, copy) | goes to the focused pane, which is the last pane the pointer moved into |
| Click in a pane | focuses it too, and does what the click does there; never required just to focus |
| Keyboard pane switch (an app key that cycles panes) | moves focus; it stays until the pointer next moves into another pane |
| Pointer leaves the window | focus stays on the last pane |
| During a pointer gesture (divider drag, text selection, canvas pan) | focus does not follow the pointer; on release it moves to the pane under the pointer if that pane differs |
| An overlay is open (picker, menu, dialog) | the overlay owns all keys, wherever the pointer is (§0 routing) |
| Active text entry (a TextField being edited; for apps that have them, a document while typing, a terminal) | keeps keyboard focus until explicitly left: Enter, Escape, a click elsewhere, or a pane-switch key. Pointer motion alone never steals typed text |
| Ring | exactly one ring, on the focused pane; the `focus` token above. A text field being edited additionally draws `field_focus` |

**Changes vs today:**
- **Editor:**
  - focus follows the pointer between panes (today: click only, AGENTS 347);
  - the pane ring replaces the 1.5 px Explorer outline;
  - document and terminal count as text-entry targets.

  Decide how Vim normal mode fits (a typing state or not) when the editor adopts this,
  and record it in nitroedit `GOAL.md`.
- **RE:** the same model as today, plus text-entry stickiness for the rename and filter
  fields, and the no-focus-change-during-drag rule.

---

## §1. Divider / Split (W-1)

- **Today, editor:**
  - drag the Explorer's right border, the terminal's top border or the AI pane's left
    border;
  - 8 px slate rail with a brighter rounded centre grip;
  - hit buffer of 56 drawable px on the Explorer side, 12 px on sides where text or
    controls begin;
  - dragging does not change keyboard focus;
  - sizes persist per workspace and clamp on window shrink (AGENTS 235–243).
- **Today, RE:**
  - `ui/split.zig` declarations (axis, minimums, automatic share, `resizable`);
  - a 3 px accent stripe on hover or drag, a 1 px resting border (`ui.zig` 5319–5327);
  - dividers own pointer presses before rows and tabs (`ui.zig` 3266–3270).

**Canonical:**

| Behaviour | Rule |
|---|---|
| Declaration | `ui/split.zig` model (`Split`: axis, minimums, share, `resizable`, gap) for every resizable boundary |
| Look | editor rail + grip; rail brightens on hover and while dragging (the editor rail is static today) |
| Hit area | per side: 56 px where the neighbour is a list or sidebar, 12 px where text or controls begin (editor rule) |
| Priority | divider hit testing runs before child widgets (RE rule; the editor equivalent is implicit) |
| Focus | a drag never changes keyboard focus |
| Clamping | on resize, each side keeps its minimum; the app persists sizes (outcome `resized`) |

**Changes vs today:**
- Editor: the rail brightens on hover.
- RE: the editor look replaces the 3 px stripe; the hit buffers become wider.

**Decide while implementing:** the grip length; whether double-clicking a divider resets
the share (not present today; default **no**).

## §2. ScrollView (W-2)

- **Today, editor:** pointer-owned scrolling. `surface_scroll.zig`: `Scroll`, `listWheel`
  with remainder, `Rows`, `tuneWheelSpring`. The spring drives the value; keyboard caret
  actions resume cursor-follow (AGENTS 347). Held j/k glide with a 6 Hz spring (AGENTS
  714).
- **Today, RE:**
  - integer `row_scroll`, `ensureCursorVisible` jumps;
  - `clampScroll` (`ui.zig` 2205–2226);
  - the picker wheel scrolls 3 rows per notch (`ui.zig` 3163–3177).

**Canonical:**

| Behaviour | Rule |
|---|---|
| Value | spring-driven offset in px; fractional wheel deltas accumulate |
| Follow | moving the selection or caret out of view scrolls by the minimum needed, keeping a margin of one row (editor: 4 columns horizontally, AGENTS 610), via the spring |
| Document switch | snaps, no animation |
| Wheel routing | the widget under the pointer; focus unchanged |
| Bounds | content shorter than the view: offset 0; never scroll past the end |

**Changes vs today:** RE lists and panes scroll smoothly instead of stepping.

**Decide while implementing:** the margin rows for list follow (default 1).

## §3. ListView + Picker overlay (W-3)

- **Today, editor:**
  - the picker model in `widgets/picker.zig`;
  - drawing in `run.zig` (panel relative to the document area, `pickerPanelRect`; rows
    13731; `drawPickerPath` 3322; long names keep the filename, `examples/…/hello.c`,
    AGENTS 369);
  - keys in `run.zig` 7492–7540;
  - a **single click accepts** the row (`run.zig` 7937–7941);
  - Tab picks a shell-history entry into the query (`run.zig` 7504–7506, 7511–7518);
  - Enter on an unmatched filename creates it (7520–7528);
  - spaces in the query are ignored for M-q and M-w matching (AGENTS 365).
- **Today, RE:**
  - own drawing (`drawPicker` `ui.zig` 6069, panel at 56% width with a 620 px minimum,
    4766–4778);
  - the first click selects, a second click or a double-click accepts (`ui.zig` 3157–3162);
  - integer wheel (3163–3177).

**Canonical:**

| Behaviour | Rule |
|---|---|
| Keys | §0 table; typing edits the query (a TextField, §5); Backspace edits; Escape closes |
| Click | **single click accepts** the clicked row (editor); hover highlights |
| Wheel | §2 |
| Placement | one geometry for every picker (editor `pickerPanelRect`); the editor golden `picker.crop.png` defines it |
| Ranking | `fuzzy.score`; whitespace-insensitive when the source enables it |
| Options (closed set) | `accept_on_tab_into_query` (shell history), `create_on_unmatched_enter` (file pickers), `ignore_query_spaces`, `status_line` (scan progress) |
| Kind | `Picker.Kind` (editor enum, `picker.zig` 27) is replaced by an app-defined tag; the stack never names `files`, `tags`, … |

**Changes vs today:**
- RE: a single click accepts instead of selecting; the panel geometry and look become the
  editor's; the wheel becomes smooth.
- Editor: none.

## §4. TreeView, with find and filter (W-4)

This is the component the user named ("collapsing/uncollapsing").

- **Today, editor (Explorer):**
  - keyboard in `file_tree.zig` 381–470:
    - Left: collapse when expanded, else go to the parent (`collapseOrParent`, 426);
    - Right: expand when collapsed, else go to the first child (`expandOrChild`, 440);
    - Enter toggles a directory or opens a file;
  - mouse in `run.zig` 9140–9165:
    - a click on a directory row toggles it;
    - a double-click on its name or icon (beyond the disclosure triangle) opens it as the
      root;
    - a click on the disclosure triangle always toggles;
    - a single click on a file opens a replaceable preview; a double-click pins it;
  - type-to-find: the query selects the next visible row containing it, ignoring case;
    Up/Down move between matches; Backspace edits; Escape restores the selection
    (AGENTS 509);
  - indentation guides, analytic disclosure triangles, rounded hover and selection
    (`tree_style.zig`).
- **Today, RE (symbol sidebar):**
  - flat rows rebuilt with `depth` (`ui.zig` 160–183, 1782–1868);
  - keyboard (3084–3103):
    - Left collapses an expanded group, else does nothing;
    - Right expands a collapsed group, else does nothing;
    - neither moves to the parent or a child;
  - a single click on any row activates it: a group toggles, a symbol jumps
    (`activateRow` 2228–2251, click 3309–3311);
  - typing goes to a visible **filter field** (`sidebarSearchRect` 4485,
    `appendFilter` 2008). The filter searches inside collapsed libraries too and shows
    the hits flat at depth 1 (1806–1820);
  - Tab switches the Symbols and Strings tabs while the sidebar is focused; in the code
    panes it cycles the main-area tabs (3031–3036, `switchTab` / `cycleTab`).

**Canonical:**

| Input | Rule |
|---|---|
| Left | collapse if expanded; else move to the parent (editor) |
| Right | expand if collapsed; else move to the first child (editor) |
| Up / Down / Ctrl+P / Ctrl+N / Home / End / Page | §0 |
| Enter | group: toggle. Leaf: outcome `opened` |
| Click on the disclosure triangle | toggle, always |
| Single click on a group row | toggle + select (both apps agree) |
| Double-click on a group row | outcome `opened`; it does **not** toggle a second time (editor) |
| Single click on a leaf | select + outcome `activated` (editor: preview; RE: jump) |
| Double-click on a leaf | outcome `opened` (editor: pin; RE: same as activated unless RE defines more) |
| Right click | select + outcome `context_requested` (§6 menu) |
| Typing, tree with **no** filter field | find: select the next visible match, Up/Down between matches, the query is shown in the footer, Escape restores the selection (editor) |
| Typing, tree **with** a filter field (option) | text goes to the field (§5); the data source returns the filtered rows; an empty query restores the tree and the expansion state |
| Selection identity | the selection follows the row's id across rebuilds, toggles and renames (RE `rebuildRows` keeps the cursor, 1788–1789; editor keeps `selected` by node id) |
| Look | `tree_style.zig`: indentation guides, triangles, icons scaled with the font, rounded hover and selection, ellipsis on overflow |
| Scrolling | §2 |
| Only one selected fill | when the tree is focused, its selection; otherwise the app may mark the "current" row (editor: the active document's file, AGENTS 506) |

**Changes vs today:**
- RE:
  - Left on a child moves to its parent; Right on an expanded group moves into its first
    child;
  - a single click on a symbol still jumps (now as `activated`), and a double-click
    becomes `opened`;
  - the editor look replaces the sidebar look.
- Editor:
  - the directory double-click threshold, per §0;
  - the file double-click no longer trusts SDL's count;
  - the file-open path stops going through `picker.show(.files, …) + .newline`
    (`run.zig` 9160–9162). That is an internal clean-up, invisible to users.

**Decide while implementing:**
- How RE's Symbols/Strings tabs combine with the tree: TabStrip (§8) above the tree.
  Default: Tab still switches them while the tree is focused, as an app command, because
  the tree does not consume Tab.
- How filter hits from collapsed groups are shown (RE shows them flat). Keep that as
  data-source behaviour.

## §5. TextField (W-5)

- **Today, editor:**
  - `CreatePrompt` (`run.zig` 514): filename entry with readline keys
    Ctrl+A/B/D/E/F (AGENTS 509);
  - `RemoteConnectPrompt` (423): Ctrl+P/Ctrl+N history, a blue focus outline, a blinking
    caret at the end, horizontal scroll that keeps the caret visible (AGENTS 521);
  - the picker query scrolls horizontally (AGENTS 367);
  - the find bar (`find.zig`).
- **Today, RE:**
  - rename overlay (`RenameState` `ui.zig` 190–215, `drawRenameOverlay` 6013,
    `handleRenameEvent` 4309): the original text is fully selected until the first
    keystroke;
  - sidebar filter (`appendFilter` / `backspaceFilter` / `clearFilter` 2008–2028).

**Canonical:**

| Behaviour | Rule |
|---|---|
| Editing | insert text, Backspace / Delete, Left / Right, Home / End |
| Readline | Ctrl+A start, Ctrl+E end, Ctrl+B / Ctrl+F char back / forward, Ctrl+D delete forward, Meta+B / Meta+F word, Meta+D / Meta+Backspace delete word (the set the editor terminal forwards, AGENTS 548) |
| Initial selection | option `select_all_on_open`; the first typed character replaces it (RE rename) |
| History | option: Ctrl+P / Ctrl+N cycle the supplied history (editor connect prompt) |
| Overflow | horizontal scroll keeps the caret visible (editor) |
| Caret | blinks, settles solid after 10 s like the document caret (AGENTS 647), shown only when focused |
| Enter / Escape | outcome `submitted` / `cancelled` |
| Clipboard | Ctrl+V / Ctrl+Shift+V paste, Ctrl+C copies the selection |

**Changes vs today:**
- RE fields gain readline keys, horizontal scroll and the caret rule.
- Editor prompts gain `select_all_on_open` where the app enables it (default off: no
  change).

## §6. ContextMenu + MenuBar (W-6)

- **Today, editor:** `tree_context.zig` `Menu` (29–96):
  - hover selects;
  - Up/Down **wrap** (62–64);
  - Enter and Tab activate;
  - Escape closes;
  - any other key closes and is consumed (`run.zig` 7125);
  - an outside click closes and is consumed.
- **Today, RE:**
  - `openContextMenu` 3896, `contextRowAt` 4032, `drawContextMenu` 5977;
  - Up/Down **clamp** (2961–2981);
  - Enter activates the hovered row; Escape closes;
  - **Ctrl+C copies the selection while the menu is open** (2957–2960);
  - an outside click closes (3255–3261).

**Canonical:**

| Behaviour | Rule |
|---|---|
| Open | at the pointer; clamped inside the window; the first row is not preselected until a key or hover moves |
| Hover | selects the row under the pointer |
| Up / Down | **wrap** (editor; menus are short, wrap is the desktop norm) |
| Enter / Tab | activate the selected row → outcome `chosen(action_id)` |
| Escape | close, consumed |
| Other keys | close the menu, consumed |
| Outside click | close, consumed |
| Items | label, optional shortcut hint, separator, disabled state; at most 32 items |

**Changes vs today:**
- RE: Up/Down wrap; Tab activates; Ctrl+C no longer copies while the menu is open (press
  Escape first).
- Editor: none.

**MenuBar (D20, reusable, unused at first):** a horizontal bar of titles. Each title opens
a ContextMenu (same items and keys as above).
- A click on a title opens or closes its menu. While one menu is open, hovering another
  title switches to it. Left/Right move between menus; Escape closes.
- Outcome: `chosen(menu_id, action_id)`.
- No app uses it in the first rounds. Do not recreate the old Programs/Running menu
  (D8).

## §7. ConfirmDialog (W-7)

- **Today, editor:**
  - close prompt (`run.zig` 2197–2201, keys 8030–8090, drawing 13885–13891);
  - Yes is preselected;
  - y/Y/h/H select Yes and n/N/l/L select No; they **only select**;
  - Left/Up select Yes; Right/Down select No;
  - Enter or a click applies;
  - the language prompt has Yes / No / Never (2146).
- **Today, RE:**
  - `handleConfirmEvent` 1395–1416:
    - y applies Yes **immediately**; n dismisses immediately;
    - h/l and Left/Right select;
    - Tab toggles;
    - Up/Down do nothing;
    - Enter applies; Escape dismisses;
  - mouse 1658–1682: hovering a button selects it; clicking outside dismisses.

**Canonical:**

| Behaviour | Rule |
|---|---|
| Buttons | 2 or 3 (Yes / No / Never), one default chosen by the app; a button may be marked `destructive` |
| Left / Right / Up / Down / h / l / Tab / Shift+Tab | move the selection between buttons |
| Letter of a button (y / n / v for Never) | choose that button; apply **immediately unless that button is `destructive`**, in which case it only selects and Enter confirms |
| Enter | apply the selected button |
| Escape | outcome `cancelled`: neither yes nor no (the operation is abandoned) |
| Hover / click | hover selects; click applies; outside click = `cancelled` |

This keeps both safety properties. The editor's "No = discard unsaved changes" is
`destructive`, so `n` still needs Enter there. RE's non-destructive confirms keep their
one-key answers.

**Changes vs today:**
- Editor: Tab moves between buttons; `y` on a non-destructive default applies
  immediately. Check each editor prompt's destructive flags against today's behaviour
  before switching.
- RE: Up/Down move; Escape and an outside click become `cancelled`. Check that RE treats
  that like its current dismiss.

## §8. TabStrip and TabStack (W-8)

- **Today, editor:**
  - buffer tabs with padded labels, explicit boundaries, an active underline, ellipses for
    clipped names or overflow;
  - clicks count in the gaps between tabs, in the top padding, and 6 px below the row
    (AGENTS 405, 523).
- **Today, RE:** `drawTabStrip` (`ui.zig` 5329–5358): the active tab gets a panel fill
  and a 2 px accent underline; a `×` close glyph; tabs 4 px apart; `tabAt` hit testing
  (1645).

**Canonical:**
- editor geometry and hit rules;
- active underline (accent);
- optional close button per tab (RE, option `closable`);
- overflow ellipsis;
- middle-click closes when closable (new, desktop norm);
- outcomes `selected(i)`, `close_requested(i)`.

**Changes vs today:**
- RE: editor look and wider hit areas.
- Editor: none (no close buttons unless the editor enables them).

### TabStack (D20): panes stacked behind tabs

A container: one slot, several panes, a TabStrip on top. It is generic. The app supplies
each pane's content; the stack owns the tab behaviour.

**Today, RE (the model):** main-area tabs beside Assembly (`ui.zig`):
- `openCallTab` 1418 re-selects an existing tab for the same target instead of opening a
  duplicate, otherwise appends and activates;
- `selectTab` 1435;
- `cycleTab` 1456 wraps;
- `closeTab` 1461: tab 0 (Assembly) can never close; closing the active tab activates
  the tab that slides into its place, or the last one, or home when none remain.

The editor's terminal tabs are a second candidate user.

| Behaviour | Rule |
|---|---|
| Visible pane | exactly one; inactive panes keep their full state, draw nothing, receive no events |
| Home tab | optional permanent first tab (option `home`); it cannot be closed (RE Assembly) |
| Open | an app-supplied identity key; opening an existing key selects that tab instead of duplicating it; otherwise insert at the end and activate (RE) |
| Select | click, or `next` / `prev` / `select(i)` operations bound by the app (RE: Tab in code panes) |
| Cycle | next and prev wrap (RE) |
| Close | × or middle-click on closable tabs; closing the active tab activates the tab that slides into its place, else the new last tab, else home (RE) |
| Focus | selecting a tab focuses its pane (D19 still applies afterwards) |
| Overflow | the TabStrip rules above |
| Outcomes | `selected(key)`, `closed(key)`, `activated_home` |

**Changes vs today:** RE gets the same behaviour from the stack. The editor's terminal
tabs adopt it in W-8.E, to be checked against `editor/terminal.zig` tab rules first.

## §9. Toast, ProgressCard, StatusBar (W-9)

- **Today, editor:**
  - toasts at the top right under the buffer tabs, fading after about 3 s;
  - a copy glyph that turns light green only on success;
  - drag-selecting the text copies it (AGENTS 469–471; `run.zig` 1577–1640);
  - work the user waits on uses a centred card with a spinner, a step label and a spring
    progress bar (AGENTS 434);
  - bottom bar: workspace chips on the left, the clock on the right, the basename centred
    when there is room (AGENTS 523).
- **Today, RE:** status-line messages (`setStatus` / `setStatusFmt` `ui.zig` 623–640,
  `drawStatusBar` 6131). Errors and progress share the line.

**Canonical:**
- **Toast:** transient messages and errors (editor behaviour, including copy feedback).
- **ProgressCard:** blocking work, centred.
- **StatusBar:** persistent state only, with left / centre / right slots.

The rule (editor, AGENTS 434): "work the user waits on is centered; incidental toasts stay
at the top right."

**Changes vs today:** RE's transient messages ("main decompiled", errors) become toasts.
RE's long analysis waits become a ProgressCard. Its status bar keeps only persistent
state.

**Decide while implementing:** which RE messages are persistent (project name, mode) and
which transient. List them in nitroreverse `GOAL.md`.

## §10. Text interaction rules (W-10)

These are shared rules, not one widget. Apps keep their own text surfaces (the editor
document, RE's assembly and C panes) and call the stack for:

| Rule | Canonical |
|---|---|
| Word | one definition of a word character, used by double-click, hover word, `*`/`#`-style lookups. Compare editor `wordContaining` (`run.zig`, used at 9209) and RE `isWordByte` (`ui.zig` 5641) / `wordAt` (3580); prefer the editor's for code identifiers; record the choice |
| Double-click | §0 rule selects the word |
| Drag | left-drag selects; a plain click clears the selection (AGENTS 353–355) |
| Hover word | after 350 ms, quiet highlight of every whole-word occurrence in the visible lines; follows the pointer, not the text (editor AGENTS 348; RE `updateHoverWord` 3628) |
| Copy | Ctrl+C / Ctrl+Shift+C copies the selection |
| Zoom | §0 |
| Jump landing | centre the line and flash an accent band that fades over 700 ms (editor `jumpFlashAlpha`, AGENTS 606); RE adopts it for its jumps |

**Changes vs today:** RE jumps gain the landing flash. RE's word definition may change if
it differs from the editor's (record which identifiers change).

## §11. CodeView: the read-only code pane (W-11)

Written in nitrostack experimental C-7 (2026-11-18) so both ports share it.

- **Today, RE:** `drawAssemblyPane` (`ui.zig` 5466) and `drawDecompilerPane` (5551):
  monospace rows (`asmLineHeight` 1.35 em, `decompCellWidth` 0.6 em), an address column,
  word marks in six colours behind text (`drawWordMarks` 5650, `mark_colors` 86), a settled
  hover word, selection by `selectRange`/`copySelection` (3783–3851), columns from
  `decompColumnAt` 3567 / `asmColumnAt` 3758; integer scrolling, no landing flash.
- **Today, editor:** no read-only pane; the document implements the §10 rules itself.

**Canonical:**

| Behaviour | Rule |
|---|---|
| Rows | per frame the app supplies only the visible rows: a gutter label (an address), the row text, sorted spans (byte range, syntax token, optional mark index 0–5) and flags (dim context, tint, current) |
| Geometry | monospace: row height round(1.35 em), cell 0.6 em, tabs to 4-column stops; the gutter is `gutter_columns` cells plus padding |
| Scrolling | §2: spring-driven, wheel under the pointer (dx scrolls horizontally), Up/Down/Page/Home/End scroll the focused pane |
| Click | left press → outcome `clicked(row, byte_column, span)`; it clears any selection and starts a drag selection |
| Drag | extends the selection across rows → `selection_changed`; focus follows the §0 drag rule |
| Double-click | §0 rule; selects the word (§10 word) → `selection_changed` |
| Right click | `context_requested(row, byte_column, span)`; the selection is kept |
| Hover word | §10: after 350 ms, every whole-word occurrence in the visible rows gets the quiet `hover_match` background |
| Word marks | span mark index 0–5 draws the RE mark colours (amber, green, pink, cyan, violet, orange) as theme tokens |
| Copy | Ctrl+C with a selection → outcome `copy`; the app passes rows covering the selection to the copy call, which writes the clipboard (multi-row text joined by newlines) |
| Jump landing | §10: centre the row (snap on a document switch) and flash an accent band fading over 700 ms |
| Zoom | per pane: Ctrl+= / Ctrl+- / Ctrl+0 when focused, Ctrl+wheel under the pointer; the top row stays in place |
| Document switch | snaps scroll to the top, clears selection, hover and flash |

**Changes vs today:**
- RE: smooth scrolling; the landing flash; Ctrl+wheel zoom per pane; hover uses the editor
  `hover_match` colour instead of `hover_word_color`; the clicked-word box/underline becomes
  an app mark if RE still wants it.
- Editor: none (it keeps its own document surface).

**Decided while implementing:** the app supplies visible rows only (no callbacks, no copy of
large documents); copy is an outcome so the app can supply rows outside the viewport.
