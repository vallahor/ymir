# Testing Titan

Titan UI is tested without a window, a GPU or a wall clock. A test drives the same code that
the clients run and reads the result as data. The design notes are in
`docs/design/titan-testing.md`; the API is `titan.testing` (`ui/ymui/titan/testing/root.zig`).

## Levels

| Level | What it proves | Tool |
|---|---|---|
| Pure layout | boxes for a style tree | `levi.LayoutStore` and `levi.solve` |
| Frame | nodes, roles, names, rects, focus | `TestHarness` and `Query` |
| Time | timers, debounce, animation curves, idle | `VirtualClock`, `TestScheduler`, `animation` |
| Equivalence | two paths give the same frame | `oracle` |
| Matrix | every variant and state of a control | `story` |

## Pure layout

Build a store from a config, add slots with styles, call `levi.solve` and compare the output
rects. No context, no clock. The conformance cases in `ui/ymui/levi/conformance_test.zig`
show the pattern; add a case there when you change a layout rule.

## Windowless harness

`TestHarness(App)` (`ui/ymui/titan/testing/harness.zig`) owns a `SimRenderer`, an input
driver and a scheduler. The app type has a draw function; the harness draws frames and keeps
a snapshot of the last one:

```zig
var h: TestHarness(CheckboxApp) = try .init(std.testing.allocator, .{});
defer h.deinit();
var app: CheckboxApp = .{};
_ = try h.settle(&app);
const check: Query = .{ .path_suffix = "check", .role = .checkbox };
try h.expect(check, .{ .name = "Label", .on = false }, null);
_ = try h.click(&app, check);
try h.expect(check, .{ .on = true }, null);
```

- Find nodes by role and name, by tag or by id path (`Query`), never by a pixel position.
- `h.expect` with a `Diagnostics` gives a message that names the node path and both values.
- Input: `click`, `key`, `type_text`, `scroll`, `resize`, `set_scale`, `set_occluded`, or a
  list of `InputOp` with `frame_with`.
- A test with a bad query gets `error.NodeNotFound`, not a crash.

## Time

- `VirtualClock` and `TestScheduler` (`ui/ymui/titan/testing/clock.zig`) replace the wall
  clock. Time moves only when the test calls `advance`, `advance_to_next_timer` or
  `run_until_idle`.
- `h.advance(&app, ms)` fires due tasks in time order and draws a frame at each fire time, so
  a timer that is due before an animation step is seen before it.
- Tasks with the same due time run by priority, then in a fixed order. A seed can shuffle the
  ties to find order bugs.
- `animation` reads a sampled trace: end value, duration, overshoot and the reduced-motion
  result. `expect_idle` proves that a settled window has no wakeups and no pending refresh.

## Input driver

`InputDriver` (`ui/ymui/sim.zig`) turns test steps into core events. It keeps the keys it
pressed itself and releases only those, so a test that ends with a held key or starts with
one from another driver stays independent.

## Oracles

`oracle` (`ui/ymui/titan/testing/oracle.zig`) compares two captures of a frame on chosen
aspects: draw commands, hit zones, tab stops and the accessibility tree. Use it to prove that
a cache, a partial redraw or a second backend gives the same frame as the plain path.
`ConformanceTable` runs a table of cases and reports the first failure.

## Layout lint

`lint` (`ui/ymui/titan/testing/lint.zig`) reads one drawn frame and reports each fault with its
tag, name, rect and source line. In a test call `h.lint_frame(&app, arena, &.{})`, or
`h.lint_sizes` for the narrow, default and wide sizes (`lint.SWEEP_SIZES`).

| Rule | The fault |
|---|---|
| `outside` | a control or a text is out of its clip or the window, and no scroll brings it back |
| `cut_text` | a text is cut at its side with no ellipsis |
| `overlap` | the hit boxes of two sibling controls overlap; a control inside one that was declared before it is an action of that row |
| `unnamed` | a control has no accessible name |
| `small_target` | a hit box has a side below 24 logical px (WCAG 2.5.8) |

- An accepted fault is an `Allow` entry with its rule, role, label and reason. `ALLOW_DEFAULT`
  accepts only links, which are in a line of text; the list of a call adds to it.
- A scroll counts only when the context knows it (`record_scroll`). Use the scroll components of
  the kit, not your own wheel code.
- Below an open modal the page is inert, so the lint does not check it. The text of a canvas names
  no element, so the lint does not check it.

## Focus

- `h.focus_walk(&app, .forward, &stops)` presses Tab until the first stop comes again and gives
  the stops in order; `.backward` presses Shift+Tab.
- `h.expect_escape_returns(&app, opener, &diag)` opens the layer of the focused opener, presses
  Escape and expects the focus on the opener.
- `h.expect_typed(&app, field, text, &diag)` types into the focus and expects the text in `field`.

## Headless scripts

A target `"@role:Name"` finds an element by its role and accessible name; `"@button:"` takes any
name. It works in each command that takes a target, but not in `expect-color`: an element has no
one text color.

| Command | What it does |
|---|---|
| `expect-layout [sizes]` | runs the layout lint on the frame, or at each size of the sweep |
| `expect-focus "@role:Name"` | the element has the keyboard focus |
| `expect-value "@role:Name" "text"` | the element holds the text |
| `expect-tab-walk [MIN]` | Tab and Shift+Tab walk one loop of at least `MIN` stops |
| `dump-roles [FILTER]` | prints the role, name and rect of each element |

The `uxa_lint_*` scripts check each main page. `docs/design/gui-audit/lint.md` lists their faults.

## Stories

`story.matrix` builds every variant times every interaction state of a control;
`ButtonStory(Ds)` draws one button per case. A new control adds a story so a DS change shows
in one frame.

## Run the tests

- While you work: `zig build check` only.
- When the change is done: the narrow filter, for example
  `zig build test_ymui -Dfilter=TestHarness` or `zig build test_ymui -Dfilter="levi conformance"`.
- Never wait on real time in a test; use the scheduler.
## Interactive UI/UX & QA specification

Automated layout lint and unit tests are necessary but not sufficient. Every UI feature,
refactor, or audit MUST satisfy the contracts below across all live screens:

### 1. Single-primitive unification

- Run a surface census before adding or fixing an interactive control (`grep` all `Editor.new`,
  `TextField.new`, and custom widget sites in `ui/app/`).
- Every surface where the user writes a prompt (main chat, side chat, Home Hub, and any future
  prompt entry) MUST reuse the same shared `Composer` component decoupled from session state,
  never a parallel single-line field or draft buffer.

### 2. Full-surface interactive coverage

Every live screen and overlay must be exercised through `ymir-gui --headless` (hovering controls,
clicking triggers, opening menus, and testing keyboard navigation), never skipped because a screen
is new or has no older counterpart:

- Home Hub (`start_view`), Main Chat, Side Chat (`/btw`), Sidebar (projects, sessions, subagent
  trees, context menus), Subagent & Workflow screens, Right Dock (`Diff`, `Files`, `Git`, `Plan`,
  `Terminal`, `Pull requests`), Settings (all navigation tabs), Usage, Command Palette, Quick
  Switcher, and Ask/Confirm dialogs.
- `ui/app/qa_fuzz_test.zig` (`zig build gui_qa`) must keep a deterministic scenario for each main
  surface across viewports (`640x480`..`1600x900`) and densities (`1.0`..`2.0`).

### 3. Hover, tooltip, and accessibility contract

- **Icon-only controls:** Every icon-only button MUST emit a non-empty hover tooltip after hover
  dwell and MUST declare a non-empty accessible name (`dump-roles` must not emit bare `@button:`
  with empty name).
- **Text rows:** Truncated titles/paths show a tooltip only when clipped; metadata tooltips
  (status, branch, waiting messages) remain available without repeating unclipped titles.
- **Shortcut hints:** Controls bound to a global shortcut should surface the shortcut in their
  tooltip or menu label, and labels must stay consistent across surfaces (no raw arrow glyphs
  like `▾` in accessible names on one screen and clean names on another).

### 4. Keyboard, focus, and prompt input contract

- **Focus walk:** `expect-tab-walk` MUST loop cleanly without dropping `ctx.focus` to `.none` on
  any screen; `Esc` from any popover, menu, or modal MUST return focus to its opener.
- **Prompt input matrix:** Every prompt surface MUST pass the full input contract:
  - `Enter` submits; `Shift+Enter` and `Alt+Enter` insert a newline without submitting;
  - Multiline paste preserves newlines;
  - Large prompts soft-wrap, auto-grow up to the configured cap, and scroll cleanly without
    overflowing their card;
  - IME composition (`ime` / `ime-commit` / `ime-cancel`) inserts text cleanly without spurious
    submits or dropped trailing characters;
  - Undo/redo and focus stability hold across viewport resizes and layout breakpoint changes.

### 5. Deterministic waits, quarantine hygiene, and performance budgets

- **No wall-clock sleeps or retry loops:** Drive time with `VirtualClock` / `advance` and settle
  on explicit state or events, never arbitrary sleeps or retries.
- **Quarantine discipline (`ui/gui/testdata/headless/SKIP`):** Every skipped script MUST name a
  tracking backlog item (`#NNNN`) and defect class. Stale skips older than 14 days must be
  triaged (fixed, unskipped, or retired) rather than left to mask regressions.
- **UI responsiveness budgets:** No synchronous host RPCs on the UI frame/poll path; snapshots
  and history pagination stay bounded; settled idle frames emit zero unrequested wakeups
  (`expect_idle`); per-frame draw paths avoid $O(N^2)$ scans or cascading `redo_frame` loops.

### 6. Proof policy (behavior vs visuals)

- **Behavior, state, focus, input, and protocol bugs:** Add a minimal failing regression test at
  the lowest layer that reproduces the bug on `main` (extending an existing capability test
  table/file before creating a new one), then fix it.
- **Purely visual changes (spacing, contrast, alignment, hover polish):** Verify with before/after
  offscreen captures at `scale=1` and `scale=2` (and hover sweeps) instead of brittle constant
  assertions.
