# ymui phase 2: stateful widgets on the element API

Status: design (plan P952, step AD1). Base: main 909c6eb4.

This document answers 8 questions for the second phase of ymui. In phase 2, every widget becomes
a chained element (`div()...`) or a kit component built from elements. Callers move to the new
API, and the old begin/end code is deleted. Nothing wraps an old widget.

Inputs:

- User order 2026-12-03: chained Zig elements on Clay, as fast as now or faster, control over
  allocations, simpler UI code, the whole UI converted, one reusable kit component per widget.
- Lesson 181: the gpui-style element API (UY1 core `yw_f0ead4c4d6b7f4c5`, UY2 components
  `yw_1cc5b9bafc7cb6a7`). At most 6 workers at a time.
- Ruling 17 (`.ymir/local/runs/main-plan-1203.md:125`): one Tab for the center strip, the diff
  view panel tabs, TerminalTabs and ImagePreview tabs. The panel tab hover covers the close x.
- The study `docs/design/ymui-gpui-study.md`: its non-goals stay (no 3-phase
  request_layout/prepaint/paint, no cross-frame layout cache).
- The kit spec of run `yw_88e22042139d1b59` (`kit-spec.md`, rules in section 2).

Decisions this design relies on (`docs/lessons/decisions/`):

| Decision | How the design uses it |
|---|---|
| `no-compatibility-layers-the-zig-ymir-replaces-the-reference-o` | No wrapper over an old widget. Each lane moves the callers and deletes the old code. |
| `gui-full-parity-plus-gpui-level-features-beyond-the-referenc` | Key contexts, hoverable tooltip, anchored flip and snap, measured lists stay in scope. Method: microui context API, dvui G1-G11, Clay. The element API lowers to the Context, so the method stays. |
| `zig-must-be-much-faster-than-the-best-reference` | `bench_elements` stays at 0 allocations per frame; a lane does not make ns per frame worse. |
| `the-zig-gui-has-every-feature-of-the-reference-gui` | A conversion keeps each feature. Frame records stay identical. |
| `gui-keeps-catppuccin-mocha-shape-fonts-icons-and-spacing-fol` | Kit components keep the shape, fonts, icons and spacing tokens. |
| `ui-code-copies-the-reference-behaviour-in-idiomatic-zig` | Behavior stays; only the code shape changes. |
| `where-zig-does-better-zig-stays-work-outside-the-plan-that-d` | Where the element path is better, it stays better. |
| `prompt-editing-keys-follow-the-reference-exactly` and `prompt-editing-cmd-ctrl-backspace-deletes-a-sub-word-alt-bac` | TextField keeps the edit engine and its keys. Only the drawing moves. |
| `diff-header-stays-on-a0301b53d-icons-measured-at-1x-and-2x` | The Tab and diff view conversions keep the diff header pixels. |
| `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t` | No lane adds git/jj views back. Settings stays full window. |
| `tui-default-theme-is-terminal` | Every kit component works in cells (`ctx.metrics.unit`) and pixels. |
| `windows-gui-only-for-now-windows-tui-later-built-with-the-ne` | No platform code in this phase. |
| `main-merges-on-fast-checks-gate-runs-after` | A lane merges after fast checks. The gate runs after the merge. |
| `default-routes-and-user-decisions-are-checked-before-each-br` | Each lane brief cites this table. |
| `worker-default-model-is-astra-6-2-medium-trial`, `fallback-to-opus-5-5-when-the-gpt-weekly-quota-ends` | Lane workers use the default model. |
| `critical-reviews-run-on-openai-chatgpt-gpt-6-2-astra-effort-h` | Only the check lane (L2) touches a gate rule; its review uses this model. |

Contradictions found: none with a recorded decision. One run artifact differs: kit-spec rule 2
asks for free functions `name(ctx, src, ..., options)`. The user order of 2026-12-03 asks for
the chained style. This design follows the user order. See decision D1.

## Current state (evidence)

- The element tree: `Element` at `ui/ymui/elements.zig:67-667`. `mount(ctx, V, target, render)`
  at `elements.zig:1440-1476` resets the `Window` and renders views. `Tree` at
  `elements.zig:1489-1540` has `open`, `lower`, `lower_id`, `begin_and_close` and `end`; `begin`
  keeps a box open for begin/end calls inside it.
- Ids: `.id(name)` at `elements.zig:429`, `.key(u64)` at `elements.zig:435`, `.with_id(Id)` at
  `elements.zig:440`, `.hit(interaction)` at `elements.zig:447`. `ctx.make_id(src, key)` at
  `ui/ymui/context.zig:467`, `make_id_of` at `context.zig:475`.
- Focus on elements: `.focusable()` at `elements.zig:497`, `.tab_index(u16)` at
  `elements.zig:501`, `.on_click(listener)` at `elements.zig:602`.
- Floating boxes: `.anchored()`, `.left()`, `.top()`, `.layer()`, `.pointer_passthrough()` at
  `elements.zig:287-312`. Caching: `.cached(key)` at `elements.zig:469`; child views at
  `elements.zig:1400-1422`.
- Retained state: `ctx.state(T, id, slot, initial)` at `context.zig:1040-1044` (G8). Users:
  `dialog.zig:122` and `:202`, `menu.zig:123` and `:140`, `popover.zig:115`, `list.zig:188`,
  `scroll_area.zig:72`, `editor.zig:80`, `tooltip.zig:93`.
- Duplicate ids: field `duplicate_ids` at `context.zig:299`, counted at `context.zig:488`, reset
  at `context.zig:1125`, written to the frame JSON at `ui/ymui/capture.zig:21`. Only 3 tests
  assert 0: `elements_test.zig:710`, `queue_test.zig:480`, `frame_test.zig:410`.
- Layers: `Layer` enum at `ui/ymui/layer.zig:21-46` (page 0, toast 5, menu 10, modal 20, tooltip
  30, drag_preview 40), `Placement` at `layer.zig:48-58`, `open_layer` near `layer.zig:225`.
  `layer_push`/`layer_pop` with a trap through `ctx.tabs.group_begin(0, true)` near
  `context.zig:945-982`.
- Focus: `Tabs` at `ui/ymui/focus.zig:39-60` (stops, traps, `visible` ring, `held`, `restore`).
  `focus_from_keyboard`, `capture_set` and `capture_release` near `context.zig:837-908`.
- IME: `composition_len` near `context.zig:1320-1371`.
- Text: `Edit` at `ui/ymui/text_input.zig:310-339` (caret, anchor, trailing,
  previous_wrap_width, top_line, first, scroll_x). The chained `Input` exists:
  `ui/ymui/input.zig:37-275`, `element` at `:283-294`, `lower` at `:296-324`. Callers own a
  `text_input.TextBuffer` (`git_panel.zig:1481`, `:1750`, `jj_panel.zig:605`, `palette.zig:1588`,
  `:1871`, `net_panel.zig:835`).
- Lists: `components.List` at `ui/ymui/components.zig:323-421` (`virtual` at `:341-420`),
  `MeasuredList` at `components.zig:423-651`, `Popover` at `components.zig:653-655`. `Menu` at
  `components.zig:657-694` wraps `menu.zig` through `window.add_ref(open)` and `alloc_slot`:
  this is a wrapper, and phase 2 removes it.
- Menu state: `menu.zig:67-84` (panes, opener, type-ahead query), `draw` at `menu.zig:207-232`.
- Drag: `State` at `ui/ymui/drag.zig:24-42`, `preview` at `:119-128`, `overlay` at `:130-152`.
- The kit folder `ui/ymui/kit/` has 37 files. Seven have no caller: spinner, clipboard, card,
  collapsible, tabs, settings_page, select.

Old-path calls in `ui/app` (non-test files, grep at 909c6eb4):

| Call | Count | Main files |
|---|---|---|
| `ctx.open(` | 24 | timeline_view 7, timeline_rail 4, ask_card 3, diff_body 3 (`:278`, `:428`, `:471`), Images 2, queue 2, diff_view, palette, rich_block_view |
| `box_begin` / `box_end` | 4 / 20 | `app.zig:4031` (draw_dock), `app.zig:5568` (draw_popup), `frame_layout.zig`, `status_more.zig:219` |
| `ymui.Overlay` | 7 | `app.zig` draw_popup 5500-5675 (`Overlay.end` at 5671) |
| `element.interact(` | 69 | rows that read input before the row; most move to `.hit` |
| `element.styled_open` | 3 | |
| `ymui.text_input` / `text_edit` | 13 / 6 | single-line fields not yet on `Input` |
| `ymui.scroll` / `scroll_area` | 6 / 4 | `timeline_view.zig:3807` scroll_list_begin (measured), MarkdownPreview, ask_card, plan_popup, plan_view |
| `column_begin`/`column_end`, `row_begin`/`row_end` | 5/10, 1/1 | layout helpers |
| `ymui.drag` | 3 | app, diff_view, frame_layout |

Other app-side layout code: `frame_layout.zig` (frame_begin 583, cards_begin 598, card_begin
614, sidebar_body_begin 654, pane_body_begin 666), `settings_controls.zig` (ctx.close 66, box_end
267), `timeline_view.zig` (draw_sideways_bar 5144, output_bar_thumb 5179, grid_rule 5323,
draw_grid 5395, output_link 7952), composer_hill at `ui/gui/paint.zig:1163`.

Duplicate tab code (ruling 17): `diff_view.zig` tab_begin 1003, tab_chrome, center_tab 1063
(`element.interact` and `box_open`), terminal_tabs 1425; `tabs.zig:164` draw;
`ImagePreview.zig:150` draw_tabs; `git_panel.zig:954` draw_tabs. The running lane
`yw_95c68f318eaf5690` (head e6b61411) adds `ui/ymui/kit/Tab.zig` and converts the diff view panel,
center and terminal tabs with identical frame records. It also adds `square_bottom`, `join`,
`paint_inset_y`, `fill_alpha_max`, `child_offset` and `border_dash` to the element. These are not
on main yet (`child_offset` has no match in `elements.zig` at 909c6eb4).

Speed baseline (lane `yw_00700d0e96a588e4`): `bench_elements` 0 allocations per frame, element
path 116064 ns, old path 129579 ns per frame.

## Q1. State ownership

Rule S1: the caller owns the value. The caller owns everything the app reads back or saves:
text buffers (`TextBuffer`), the selected index, open/closed when the app opens a popup from a
command, the scroll offset when the app scrolls by command (follow mode, goto). The caller passes
a pointer (`Input.new(.none).value(&buf)`, `input.zig:37-275`).

Rule S2: the widget owns its private state in the retained store. Hover start time, press, drag
start, type-ahead query, menu panes, highlight row, measured row heights, scrollbar drag: these
live in `ctx.state(T, id, slot, initial)` (`context.zig:1040-1044`). The state struct holds
indices, not pointers (kit-spec rule 2). The store is keyed by the element id, so the state follows
the id.

Rule S3: the Context owns cross-widget state: focus, the Tab ring, capture, hover and press of
the current frame, IME composition, open layers. A widget reads it through the Context; it does
not copy it.

Rule S4: no allocation per frame. A retained state struct has a fixed size. A list with
measured heights keeps a fixed-capacity array or a caller-owned array, never a per-frame
allocation.

Ids. The duplicate-id bugs came from sibling element trees that took the same id, and from text
items with no key (K23 report). Rules:

- I1: an element id is the parent id mixed with a local name. The local name is `.id("name")`,
  `.key(u64)` or `@src()` of the kit call. `ctx.make_id(src, key)` (`context.zig:467`) stays the
  only hash.
- I2: an element made in a loop must have `.key(stable_key)`. The key is the model key (row id,
  session id, path hash), never the loop index when rows can move.
- I3: a text item that has an interaction or a retained state needs a key or a source position.
  A plain text item has no id and no retained state.
- I4: two sibling trees (two `mount` calls, or a `view()` inside a `mount`) get a root id each
  from their view: `elements.view` (`elements.zig:1400`) mixes the view address or an explicit
  `.id`. Two mounts with the same root name are a duplicate.
- I5: a duplicate id is a test failure. `ymui.testing` asserts `duplicate_ids == 0` after every
  recorded frame, not only in 3 tests (see Q7).

## Q2. Layers and overlays

One model: a popup is an element with `.anchored()` and a `Layer`. The element API gets one
primitive, `Popup` (lane L3), and the kit builds Popover, Menu, Tooltip, Dialog, Toast and the
drag preview on it. The `Overlay` begin/end path in `app.zig` draw_popup (5500-5675) and
`components.Menu` (`components.zig:657-694`) are deleted.

- Z order: the `Layer` enum (`layer.zig:21-46`) stays the only order: page < toast < menu < modal <
  tooltip < drag_preview. Inside one layer, the later popup draws on top. No numeric z on the
  element.
- Anchoring: `.anchor(id, placement)` takes the trigger element id and a `Placement`
  (`layer.zig:48-58`). The popup reads the trigger rectangle of the last frame (the Context keeps
  it by id). Flip and snap to the window edge use the existing `open_layer` math
  (`layer.zig` near 225). `.left()` and `.top()` (`elements.zig:294-302`) stay for a pointer
  anchor (context menu, drag preview).
- Hit testing: the topmost layer under the pointer takes the event. `.pointer_passthrough()`
  (`elements.zig:310`) makes tooltips and drag previews transparent to the pointer.
- Outside click: `Popup.dismiss_outside()` closes the popup when a press lands outside the popup
  and outside its trigger. The caller's `*bool` open flag goes to false; the result reports
  `closed`.
- Escape closes the innermost popup and returns the focus to the trigger (kit-spec rule 2).
- Focus trap: `.trap()` on a modal calls the existing `layer_push` trap
  (`ctx.tabs.group_begin(0, true)`, `context.zig:945-982`). Menus and popovers do not trap; they
  close on Tab out.
- Hover bridge: a hoverable tooltip (decision `gui-full-parity-plus...`) keeps the tooltip open
  while the pointer moves from the trigger into the tooltip, with the retained timer in
  `tooltip.zig:93`.

## Q3. Focus and keyboard

- Tab order: `.focusable()` and `.tab_index(n)` (`elements.zig:497-501`) register a stop in
  `Tabs` (`focus.zig:39-60`). The order is the tree order, then `tab_index`. A disabled element
  is not a stop.
- Focus ring: drawn only after keyboard focus (`focus_from_keyboard`, `context.zig:837-908`;
  `Tabs.visible`). The kit draws the ring at the frame edge as an outline element. The ring does
  not change layout: it is a paint-only border (no inset change), so it never moves text.
- Key routing: the focused element gets keys first. Then its key context chain (decision
  `gui-full-parity...`: key contexts) goes up to the root. A popup layer routes keys before the
  page. Listeners use `cx.listener(f)` from `mount`.
- IME: the focused TextField reports its caret rectangle; the Context keeps the composition
  (`composition_len`, `context.zig:1320-1371`). The text is drawn with the marked range.
- TextField and Editor are elements (lane L6). The edit engine `Edit` (`text_input.zig:310-339`)
  stays the model: caret, anchor, trailing, previous_wrap_width, top_line, first, scroll_x. The
  element derives one content box from frame and padding. Placeholder, text, selection and caret
  use the same origin, font metrics, scroll offset and clip (ymir-ui skill, section 2). Only the
  focused field draws a caret. `Input` (`input.zig:37-324`) already does this for one line; L6
  moves the 13 `ymui.text_input` and 6 `text_edit` callers to it and deletes the old drawing
  functions. The keys stay (`prompt-editing-*` decisions).

## Q4. Scroll and virtual lists

- ScrollArea is an element: `div().scroll(.y, &offset)` or a retained offset when the caller
  passes none. Lane L1 adds `child_offset` (commit 285b2e60 on `ymir/yw_95c68f318eaf5690`): a clip
  box takes the caller scroll offset. The scrollbar is a paint-only child of the clip box; its
  drag state is retained by id (S2).
- List: `List.virtual(count, row_height, render_row)` renders only the visible rows. The current
  `components.List.virtual` (`components.zig:341-420`) already does this on elements; phase 2 keeps
  it and adds keys (I2) and roving keyboard selection.
- MeasuredList: rows of different heights. The current one is `components.zig:423-651`. The
  timeline uses the old `scroll_list_begin` with `.measured` (`timeline_view.zig:3807-3817`); lane
  L12 moves it to `MeasuredList`. Measured heights live in a caller-owned fixed array or the
  existing band sums (`timeline_view.zig:474`), never a per-frame allocation.
- Allocations: an element node comes from the `Window` arena that `mount` resets
  (`elements.zig:1440-1476`). A list adds nodes only for visible rows. `bench_elements` must stay
  at 0 allocations per frame; each list lane adds a bench row (1000 rows, 40 visible).

## Q5. Escape hatches

Some pixels have no box: composer_hill (`ui/gui/paint.zig:1163`), the timeline grid rule and
sideways bar (`timeline_view.zig:5144`, `:5179`, `:5323`, `:5395`), dashed borders, tab joins, the
diff body circles (`diff_body.zig:420-428`). Today they use `ctx.open` with a `floating`
declaration. The element API needs:

- Exact insets: `.pad_exact(top, right, bottom, left)` in metric units, and `paint_inset_y` (L1).
  Values scale with `ctx.metrics` (cells and pixels).
- Edge shapes: `square_bottom`, `join` (tab joins), `border_dash` (dashed border),
  `fill_alpha_max` (all from L1).
- Custom paint: `.paint(fn(*Painter, Rect, *const T) void, data)`. The element keeps its layout
  box; the function adds draw commands in that box at lowering time. composer_hill and the grid
  become paint functions. The data is a pointer to caller memory, so no copy and no allocation.
- Floating offsets: `.anchored().left(x).top(y)` already exists (`elements.zig:287-302`) and
  replaces `declaration.floating` in `diff_body.zig:272`, `:420`, `:464`.

No escape hatch keeps a begin/end box open. A part that needs children uses `.child()`.

## Q6. The kit

One owner per widget. Each component is one file `ui/ymui/kit/<Name>.zig`, one re-export line in
`components.zig`, a kit test seen red first, a `ComponentsPage` gallery entry and a row in
`docs/ymui-kit.md` (ymir-ui skill, section 5). The API is chained: `Name.new(...)` returns a
builder; `.element()` returns an `Element`; values go in by pointer; the result struct comes from
the listener or from `.result(ctx)`.

| Component | Chained API | Replaces | Lane |
|---|---|---|---|
| Tab, TabStrip | `Tab.new(label).selected(b).closable().on(...)` | `diff_view.zig` tab_begin 1003, tab_chrome, center_tab 1063, terminal_tabs 1425; `tabs.zig:164`; `ImagePreview.zig:150`; `git_panel.zig:954`; `kit/tabs` (0 callers) | L1 (running), then L3 makes it an element |
| Popup (primitive) | `div().popup(layer).anchor(id, .below).dismiss_outside().trap()` | `ymui.Overlay`, `layer.zig` begin/end use | L3 |
| Popover | `Popover.new(&open).anchor(id, .below).child(...)` | `popover.zig`, `components.Popover` | L4 |
| Menu, ContextMenu | `Menu.new(&open).anchor(id).item("Copy").shortcut("Cmd+C")...` | `menu.zig`, `components.Menu` (a wrapper), `context_menu`, `dropdown_button` | L7 |
| Tooltip | `div().tooltip("Text")` or `Tooltip.new("Text").side(.below)` | `tooltip.zig` begin/end | L8 |
| Dialog, AlertDialog | `Dialog.new(&open).title("Discard?").body(...).actions(...)` | `dialog.zig` begin/end | L8 |
| ToastHost | `ToastHost.new(&toasts)` | app toast drawing | L8 |
| TextField | `Input.new(.none).value(&buf)` (exists) | `text_input` drawing functions, `text_edit` widget use | L6 |
| Editor | `Editor.new(&buf).lines(n)` | `editor.zig` begin/end | L6 |
| ScrollArea | `div().scroll(.y, &offset)` + `ScrollBar` | `scroll_area.zig`, `scroll.zig` begin/end | L5 |
| List, MeasuredList | `List.virtual(...)`, `MeasuredList.new(...)` | `list.zig`, `measured_list.zig`, `scroll_list_begin` | L5, L12 |
| Split | `Split.new(&fraction).axis(.x)` | draw_dock box_begin (`app.zig:4031`) | L10 |
| Card, Pane | `Card.new().title(...)` | `frame_layout.zig` cards_begin/card_begin | L10 |
| DragPreview | `div().drag_preview()` | `drag.zig` preview/overlay (`:119-152`) | L14 |
| Painted | `div().paint(f, data)` | composer_hill, grid_rule, sideways bar | L11 |

Old widgets with no caller (spinner, clipboard, card, collapsible, tabs, settings_page, select in
`ui/ymui/kit/`) are either rebuilt as the owner above (card, tabs) or deleted in L15 with their
gallery entries.

## Q7. Checks

Each lane runs the AGENTS.md lane checks: `zig build check -Dgui`, the `-Dfilter` tests of its
areas, `zig fmt` on changed files, and the zig-lang "Before handoff" list. Phase 2 adds four
checks.

1. Frame-record identity. Before the first edit, the lane records the frames of every scene it
   touches with `ymui.testing` `record` at s1 and s2, rest and hover (and open, for popups). After
   the conversion the records are identical (`ui/app/testdata/*_cells.txt`, `*_pixels.txt`). A
   difference needs a cited reason in the commit and the report.
2. Duplicate ids. `ymui.testing` asserts `duplicate_ids == 0` (`context.zig:299`) after each
   recorded frame. Today only 3 tests assert it (`elements_test.zig:710`, `queue_test.zig:480`,
   `frame_test.zig:410`). L2 moves the assert into the `Testing` frame end, so every frame test
   checks it.
3. Old-path lint. A Zig tool `tools/ui_lint.zig`, run by a build step `ui_lint` that `zig build
   check` depends on. It fails when a file in `ui/app` calls `ctx.open(`, `ctx.close(`,
   `box_begin`, `box_end`, `element.styled_open`, `ymui.Overlay`, `row_begin`, `column_begin` or a
   removed widget. An allow file `tools/ui_lint_allow.zon` lists each file with its current count.
   A count may only go down; a lane that moves callers lowers its counts in the same commit. L15
   empties the file and deletes the allow mechanism.
4. Second-implementation check. Each kit component declares the StyleIds and tokens it owns in
   `ui/ymui/kit/owners.zig` (for Tab: the tab looks, the tab close look and the tab join token).
   `ui_lint` fails when an owned StyleId or token appears in a file other than its owner. The diff
   view panel tabs of ruling 17 used the tab looks outside a tab owner, so this check finds that
   case. The rule for authors: a widget that looks like a kit widget is the kit widget; extend the
   owner with an option, never copy it.
5. Allocations and speed. A lane that touches `ui/ymui/elements.zig` or a list runs `zig build
   bench_elements -Doptimize=ReleaseFast -- 100 200` and reports ns per frame and 0 allocations
   per frame for each row. The element path must not be slower than the last report by more
   than the bench noise (see D5).

## Q8. Lane plan

Rules for all lanes: base is the merged main at lane start. One writer per file: the owned files
below do not overlap inside a group. `ui/ymui/elements.zig` has one owner per group. A group starts
when the lanes it depends on are merged. Each lane is 25-60 turns. At most 6 workers at a time
(lesson 181).

| Lane | Topic | Owned files | Kit component | Acceptance | Group |
|---|---|---|---|---|---|
| L1 | Tab (running `yw_95c68f318eaf5690`) | `kit/Tab.zig`, `elements.zig` (edge shapes, child_offset), `diff_view.zig` tabs, `tabs.zig`, `ImagePreview.zig` tabs, `git_panel.zig` tabs | Tab | identical frame records; panel tab hover covers the x (ruling 17); one tab implementation left (grep tab_chrome, draw_tabs: 0) | G0 |
| L2 | Checks | `tools/ui_lint.zig`, `tools/ui_lint_allow.zon`, `ui/ymui/kit/owners.zig`, `build.zig` (ui_lint step), `ui/ymui/testing.zig` (duplicate assert) | none | lint red on a planted `ctx.open` in ui/app, then green; owned-StyleId check red on a planted copy; every frame test asserts 0 duplicate ids | G0 |
| L3 | Element core | `elements.zig`, `layer.zig`, `context.zig` (trigger rects by id) | Popup primitive; Tab moves from begin/end to an element | `.popup .anchor .dismiss_outside .trap .scroll .paint .pad_exact` tests seen red first; Tab frames identical; bench 0 allocs | G1 |
| L4 | Popover | `kit/Popover.zig`, delete `popover.zig`, `components.zig` Popover line | Popover | outside-click and Escape tests; focus returns to trigger; flip at the window edge test | G2 |
| L5 | Scroll and lists | `kit/ScrollArea.zig`, `kit/List.zig`, delete `scroll_area.zig`, `list.zig`; callers `MarkdownPreview.zig`, `ask_card.zig` (scroll part), `plan_popup.zig`, `plan_view.zig` | ScrollArea, List, MeasuredList | identical frames; wheel and bar drag tests; bench row 1000 rows 0 allocs | G2 |
| L6 | TextField and Editor | `input.zig`, `text_input.zig` (drawing removed, `Edit` stays), `editor.zig`, the 13 `ymui.text_input` and 6 `text_edit` caller sites | TextField, Editor | caret, selection and scroll tests at start, end and across the clip; two stacked fields: one caret; IME marked range test; prompt key tests unchanged | G1 |
| L7 | Menu | `kit/Menu.zig`, delete `menu.zig` and `components.Menu`; `ctx_menu.zig`, `skills_menu.zig`, app menu, crumb_menu | Menu, ContextMenu | keys Up/Down/Home/End/Enter/Escape/type-ahead tests; submenu test; Skills popover scene identical | G3 |
| L8 | Tooltip, Dialog, Toast | `kit/Tooltip.zig`, `kit/Dialog.zig`, `kit/ToastHost.zig`, delete `tooltip.zig`, `dialog.zig`; `CleanupDialog.zig`, `Continuation.zig`, app toasts | Tooltip, Dialog, ToastHost | hoverable tooltip test; focus trap and return test; notices 24 px from edges (ymir-ui approved scenes) | G3 |
| L9 | Popup host | `app.zig` draw_popup (5500-5675), `palette.zig`, `mention.zig`, grammars popup, `settings_controls.zig` layer use | none (uses Popover, Dialog) | `ymui.Overlay` count 0; palette scene identical (opens below the tab bar) | G3 |
| L10 | Frame, dock, split | `frame_layout.zig`, `app.zig` draw_dock (3995-4052) | Split, Card | box_begin/box_end counts in these files 0; dock resize test; frames identical | G1 |
| L11 | Painted parts and small boxes | `ui/gui/paint.zig` composer_hill, `status_more.zig`, `settings_controls.zig` box_end, `crumb_menu` card | Painted | composer_hill frames identical at s1/s2; status_more box_begin 0 | G2 |
| L12 | Timeline | `timeline_view.zig`, `timeline_rail.zig` | uses MeasuredList, Painted | `ctx.open` 0 in both files; follow and goto tests unchanged; bench row for the timeline list | G3 |
| L13 | Diff body and blocks | `diff_body.zig`, `Images.zig`, `queue.zig`, `rich_block_view.zig`, `ask_card.zig` (open calls) | uses Painted, anchored | `ctx.open` 0 in these files; diff header pixels identical (decision `diff-header-stays-on-a0301b53d...`) | G3 |
| L14 | Drag previews | `drag.zig`, drag sites in `app.zig`, `diff_view.zig`, `frame_layout.zig` | DragPreview | drag preview draws on `drag_preview` layer, pointer passthrough test; frames identical | G2 |
| L15 | Delete and docs | `ui/ymui/root.zig` exports (box_begin, box_end, row_begin, column_begin, Overlay, ...), unused kit files, `docs/ymui-kit.md`, `docs/ymui-elements.md`, `tools/ui_lint_allow.zon` | none | allow file empty and removed; `docs/ymui-kit.md` "Old widgets that stay for now" removed; bench 0 allocs and ns not worse than baseline | G4 |

Groups and order:

- G0 (now): L1 (running), L2. 2 workers.
- G1 (after L1): L3, L6, L10. 3 workers. L3 alone owns `elements.zig`.
- G2 (after L3): L4, L5, L11, L14. 4 workers. `frame_layout.zig` passes from L10 to L14.
- G3 (after L4, L5, L11): L7, L8, L9, L12, L13. 5 workers. `app.zig` has one owner (L9).
- G4 (after all): L15. 1 worker.

A lane that needs a new element method does not edit `elements.zig` outside G1. It asks the L3
owner during G1, or it files the method for a small core lane between groups.

## User decisions

| Id | Question | Options | Recommendation |
|---|---|---|---|
| D1 | API style of kit components | (a) chained builders `Name.new(...)...` (user order 2026-12-03); (b) free functions `name(ctx, src, ..., options)` (kit-spec rule 2); (c) both | (a): it is the user order. Kit-spec rule 2 is superseded for the call shape; its other rules stay. |
| D2 | Where widget state lives | (a) value in the caller, private state in `ctx.state` by id, cross-widget state in the Context; (b) all state in caller structs (gpui entities); (c) all state retained by id | (a): simple call sites, no allocation, and it is what the code does now (`context.zig:1040`). |
| D3 | How strict the old-path lint is | (a) in `zig build check`, allow file with counts that only go down; (b) in the gate `doc_check` step only; (c) a review rule with no tool | (a): lanes run `check`, not the gate, so only (a) stops a new direct call before merge. |
| D4 | The Tab lane L1 ships `Tab.begin`/`end` | (a) merge it now to fix the ruling 17 hover gap, then L3 makes Tab an element; (b) rework L1 to an element before merge | (a): the visible bug is fixed sooner and L3 owns `elements.zig` anyway. |
| D5 | Speed bar per lane | (a) each element or list lane reports bench rows and may not be slower than the last report beyond noise (2 %); (b) only L15 measures; (c) a fixed budget in ns per frame | (a): the order says "as fast as now or faster", and a late measure hides which lane cost speed. |
| D6 | Frame records during conversion | (a) identical records required, a difference needs a cited reason; (b) allow small pixel changes with an approved capture | (a): it is the ymir-ui skill rule and keeps each lane reviewable without captures. |
