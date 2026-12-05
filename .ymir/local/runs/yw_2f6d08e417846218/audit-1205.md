# UI audit of the Zig GUI (2026-12-05)

Base: main `b5e6220d7` (tip of `int/1203-w8`). Rules: the `ymir-ui` skill, section 6 (D1 to D12),
and `references/audit.md`. Principles and sources: `principles.md` in this folder.

Evidence: **source trace only**. No build, no headless run and no capture was made in this lane.
A finding with "rendered: user report" has the symptom from the user and the cause from the
source. Each fix lane starts with a frame test that fails (D12).

Not findings:

- Behavior that a decision in `docs/lessons/decisions/` records. The decision is named.
- Gaps G1 to G24 (`docs/design/gui-gaps-lanes.md`), Q8 lanes L1 to L15
  (`docs/design/ymui-phase2.md`) and F1 to F5, M1 to M4 (`docs/design/ui-audit-1204.md`). They
  are referenced by id.

Status of the 1204 findings, read in the source:

| 1204 id | Today |
|---|---|
| F1 menu inset | Fixed: `Space.menu_row_gap` and `Space.menu_hover_inset` (`ui/ymui/metrics.zig:37,39`), rule A11. |
| F2 title under the traffic lights | Open in a narrow frame: see S5. |
| F2b Settings is hard to leave | Done: Settings is a centered modal, 960 x 720 at most (`ui/app/app.zig:3299-3303`), by the user decisions of 2026-12-04 (lessons 191 and 204). The decision file `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t.md` still says "Settings take the whole window". See S3. |
| F3a under-pace ink | Fixed: `ui/app/usage_view.zig:399` `.under => .success`. |
| F3b, F4, F5 | Not checked again. |

Size: S = under 25 turns, M = 25 to 45, L = 45 to 60.

## Settings window

### S1 Major: on the Checks page a check and its "Format X files" row draw side by side, and the switch has a different x in each row

- User sees: the "go" switch at the left, the "rust" switch in the middle, the "typescript"
  switch at the right. The "Format go files" row is beside the "go" row, not below it.
  Rendered: user report.
- Where: `ui/app/CodeChecks.zig:296-300` opens the row of the check and keeps it open with
  `defer SettingsRow.end(ctx)` until the end of the loop body. `:304` draws the switch
  (`ck_on_<id>`) in the control slot. `:313-336` then opens the "Format {s} files" row
  (`:330`, `defer` at `:334`) while the first row is still open, so the format row is a child of
  the control slot of the check row.
- Why the x changes: the control slot has the width of its content (`.fit`,
  `ui/ymui/kit/settings_row.zig:171-176`). Its content is the switch plus the whole format row,
  and the width of that row comes from the format command text (`gofmt` and
  `rustfmt --emit stdout --quiet` differ). The text column gets what is left
  (`settings_row.zig:147-150`). "typescript" has no formatter (`CodeChecks.zig:95-98`), so its
  slot holds only the switch and the switch is at the right edge. The Language servers rows
  (`:366-374`) have one switch each and align.
- Also: the hairline of the format row draws inside the check row (`settings_row.zig:156-158`),
  and the format row moves in or out of the control slot when the check is switched
  (`CodeChecks.zig:313` `ch.enabled`).
- Rule: D4 (a row closes before the next row opens), D3 (one right edge for the controls).
- Fix: end the check row with `SettingsRow.end(ctx)` after the switch (as
  `ui/app/InstallSkills.zig:474-485` does), then draw the format row as a sibling. No `defer`
  across a second `SettingsRow.new`.
- Check: a test in `ui/app/settings_window_test.zig` with the default checks, at 1280 and at a
  narrow width: `x + width` of `ck_on_go`, `ck_on_rust`, `ck_on_typescript`, `ck_fmt_go` and
  `ck_srv_gopls` are equal within 1 physical px; the rect of the "Format go files" row starts at
  or below the bottom of the "go" row. Red before the fix.
- Size / lane: S / UA1.

### S2 Major: a dependent row has no rule, so each page nests in its own way

- User sees: nested rows with a different inset on each page.
- Where: Checks puts the dependent row in the control slot (S1). Skills draws the skills of a
  group as rows with no indent and the title "group/sub" (`ui/app/InstallSkills.zig:467-486`).
  `SettingsRow` has no option for a child row (`ui/ymui/kit/settings_row.zig:36-48`).
- Rule: D4 (a dependent row is a sibling, indented by one token, control in the same column).
- Fix: one option on the kit component, `SettingsRow.child(true)`: the text column gets a
  left inset of `Space.xl` (16 px; 2 cells), the control slot keeps its right edge, the hairline
  starts at the inset. Use it for the format rows (`CodeChecks.zig:330`) and the skills of a
  group (`InstallSkills.zig:474`, title = the skill name without the group). Gallery entry and a
  row in `docs/ymui-kit.md` (K4).
- Make the fault impossible: `SettingsRow.begin` reports an error in a test frame when it
  runs while the control slot of another row is open, in the way that Q8 L2 plans the
  duplicate-id assert (`docs/design/ymui-phase2.md:281`). Then D4 needs no reviewer.
- Check: kit test in `ui/ymui/settings_kit_test.zig`: the title of a child row starts 16 px
  (s1) right of the title of its parent; both controls have the same right edge. A second
  test: a row opened in a row fails the frame.
- Size / lane: S / UA1 (same lane as S1: the same files).

### S3 Major: the Settings window has one fixed size; the user cannot resize it

- User asks (2026-12-05): a Settings window that can be resized, an action that puts it back to
  the default size, and the size saved.
- Where: the size is computed in two places that must agree: the dialog,
  `Dialog.new().inset(margin).max_size(frame_metrics.modal_max)` (`ui/app/app.zig:3299-3302`),
  and the layout inside it, `Dialog.inset_size_capped(m, modal_inset(m), m.modal_max)`
  (`ui/app/settings_window.zig:143`, `Sizes.of`). `modal_max` is 960 x 720
  (`ui/ymui/metrics.zig:311`). `ui/ymui/kit/dialog.zig` has no resize option (no "resiz" in
  the file). No size is saved: no settings size key was found in `ui/gui` or in
  `SettingsPages.ClientSettings`. `ui/app/settings_window_test.zig:255-256` asserts the fixed
  size.
- Decisions: lesson 191 (2026-12-04): Settings opens as a modal. Lesson 204 (2026-12-04): the
  modal was too large; make it smaller and use its width better. The request of 2026-12-05
  adds resize, a saved size and a default-size action. The file
  `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t.md` still says "Settings take
  the whole window". Main records one decision file that replaces that sentence, before the
  lane.
- Rule: checklist "Actions": a surface that the user can resize saves its size and has an
  action that restores the default.
- Fix:
  1. Kit: `Dialog.resizable(&size)`: drag handles on the right, bottom and corner edges, a
     resize pointer, limits from `min_size` to the frame minus the inset; keyboard: none
     needed. The caller owns the size.
  2. App: one size value for the dialog and for `Sizes.of` (remove the second computation).
     Default 960 x 720. Minimum: the narrow layout already works from the 52 px rail
     (`settings_window.zig:156`).
  3. Header: an `IconButton` "Default size" (tooltip and accessible label), shown only when the
     size is not the default, next to "Restore defaults" (`settings_window.zig:85-93`).
  4. Save the size in the client state, as `chat_width` and `ui_scale` are saved
     (`ui/gui/state.zig:18`, `ui/gui/state_bridge.zig:113-119`,
     `SettingsPages.ClientSettings` at `ui/app/SettingsPages.zig:54`). Clamp on load to the
     frame.
  5. Content: one width rule for all pages (S6).
- Check: screen test: drag the corner by (+100, +50): the rect of `settings_window` grows by
  that; close and reopen: same size; press "Default size": 960 x 720; a saved size larger than
  the frame is clamped. Update the test at `settings_window_test.zig:242-261`.
- Open point for the user or main: "window" is read here as the modal inside the app window.
  A separate OS window is a different lane.
- Size / lane: M / UA2.

### S4 Major: 23 switches have no accessible name

- Where: `Toggle.draw(ctx, @src(), "", ...)` passes an empty text, and the switch uses that text
  as its accessible label (`ui/ymui/kit/toggle.zig:94`). Sites: `SettingsPages.zig` 9,
  `settings_window.zig` 6, `CodeChecks.zig` 3 (`:304`, `:338`, `:374`), `InstallSkills.zig` 2
  (`:453`, `:477`), `WorkerProfiles.zig` 2, `settings_plugins.zig` 1.
- Rule: D7 (a control with no visible text takes the name of its row).
- Fix: in the kit, not at 23 call sites: `SettingsRow.begin` records its title for the frame,
  and a control with an empty label in the control slot takes it. Or add
  `Toggle.Options.accessible_label` and let `SettingsRow` offer `row.toggle(&on, options)`.
  Choose the first one if it needs no new state.
- Check: frame test: the recorded switch of the "Shadows" row has the semantic `toggle` and the
  label "Shadows".
- Size / lane: S / UA3.

### S5 Minor: in a narrow frame the Settings header can still sit under the traffic lights

- Where: `modal_inset` is `.sm` (4 px) when the side panel does not fit
  (`ui/app/settings_window.zig:123-125`; under 800 px wide, `metrics.zig:310`). The header has
  `.px(.md)` (`settings_window.zig:78-79`) and does not read `ctx.title_inset`; only
  `ui/app/title_strip.zig:86,96` does. So the title starts 12 px from the left and 4 px from the
  top of the window.
- Rule: 1204 F2 (content clears the window controls). Not rendered: the native lights are not in
  a headless frame (1204 M3).
- Fix: in the narrow case, a top inset of at least the title strip height, or a lead spacer of
  `@max(md, ctx.title_inset)` in the header, as `title_strip.zig:96`.
- Size / lane: S / UA2 (it changes the same size code).

### S6 Minor: the width of the page column has two rules

- Where: Providers and the pool page cap the column at 720 (`settings_providers.zig:1368`,
  `settings_pool.zig:862`, `controls.PAGE_WIDTH_MAX`). The other pages and About use
  `.max_width(null)` (`settings_window.zig:1036`, `:1059`).
- Rule: D11 (one rule in one place). By decision (lesson 204) the content uses the width of
  the modal, so `.max_width(null)` is not a fault.
- Today the modal is 960 wide with a 208 px rail: the content is 752 px and the two pages are
  32 px narrower than the others. With a resizable window (S3) the difference grows.
- Fix: `Window.content` owns the width rule; Providers and the pool page drop their own cap.
  Open point for main with S3: in a very wide window, do the rows fill the width (lesson 204)
  or stop at a cap, aligned left? This audit proposes: fill up to 2 x 720 px, then stop.
- Size / lane: S / UA2.

### S7 Minor: the Checks page draws the built-in defaults before it has the files

- Where: `ui/app/CodeChecks.zig:262-265`: when not loaded, `load_from_texts(gpa, null, null)`
  fills the defaults (all on) and asks for the load. The switches can change by themselves when
  `checks.json` arrives.
- Rule: D8 (loading keeps the frame and does not show values that are not known).
- Fix: while the load is pending, draw the rows with disabled switches (or a shimmer line),
  then the values.
- Size / lane: S / UA1.

### S8 Minor: raw numbers in the kit settings row

- Where: `ui/ymui/kit/settings_row.zig:27-32` (24, 8, 36, 28, 160), `:161-162` (10), `:176`
  (8), `:201` (3), `:208` (6).
- Rule: D1. Tokens with these values exist: 24 `xxl`, 8 `md`, 10 `row_gap`, 6 `text_pad`,
  3 `tab_gap`; 28 is `ControlSize.medium`.
- Fix: use the tokens; keep the cell values. The frame record must not change (K5).
- Size / lane: S / UA1.

### Note

- `CodeChecks.zig:364`: the title "gopls (lsp)" repeats the section header "Language servers".
  Drop the suffix if the user agrees; it is a text change (update its test).

## Whole GUI

### W1 Major: markdown has three drawing paths and none is a component

- Where: (a) chat replies draw in `ui/app/timeline_view.zig` (9749 lines) with the parser and
  helpers of `ui/app/markdown.zig` (1498 lines). (b) The file view borrows the whole timeline
  view: `ui/app/MarkdownPreview.zig:33-35` holds a `Timeline` and a `timeline_view.View`,
  `:117` calls `timeline_view.draw` with `.document = true`, and `timeline_view.zig` has 20
  uses of `options.document` or `view.document` (`:2079`, `:4275`, `:4354-4384`, `:4484-4508`,
  `:4724-4730`, `:4908`, `:5222-5288`). (c) The kit has
  `ui/ymui/text_view.zig` (739 lines, `text_view`, `text_view_selectable`) with 0 uses in
  `ui/app`. Dialogs and cards (`CleanupDialog`, `Continuation`, `EndSession`, `QuitDialog`,
  `ask`, `ask_card`, `card`) use `markdown.zig` helpers on their own.
- Rule: D11. User example of 2026-12-05: one markdown component, extended, not two.
- Fix and lanes: `kit-gaps.md`, row "Markdown". Size L, lane K1.

### W2 Minor: 240 raw `N * scale` sizes and 15 raw `.fixed` sizes in `ui/app`

- Where: `N * scale` by file: `timeline_view.zig` 46, `queue.zig` 25, `usage_view.zig` 19,
  `palette.zig` 19, `plan_popup.zig` 15, `timeline_rail.zig` 13, `ImagePipeline.zig` 12,
  `status_more.zig` 11. `.fixed = N`: `mention_chips.zig:803` (440, not scaled),
  `palette.zig:1576,1607`, `queue.zig:1175`, `status_more.zig:422`,
  `settings_window.zig:828`, `spacing_settings.zig:130`, `Images.zig:405`,
  `timeline_view.zig:5589,7251,8720,8722,9702`. Two more are 1 px rule lines drawn by hand,
  not with `Rule`: `sidebar.zig:2257`, `timeline_view.zig:9283`.
- Rule: D1. Many of these are reference values (A9: 28-pt rows). They are still raw numbers at
  the call site, so two screens can drift.
- Fix: no sweep. Each lane that touches a file moves its raw numbers to tokens or to a kit
  component (a 24 or 28 px row is `ControlSize`). `mention_chips.zig:803` is a fault now: a
  width that does not scale. Add the count to `zig build ui_lint` so that it cannot grow
  (Q8 L2 owns `tools/ui_lint.zig`).
- Size / lane: S for the lint count / UA4.

### W3 Minor: empty and "none" cases are bare labels

- Where: 78 literal "No ..." or "Nothing ..." texts in `ui/app` (non-test); `EmptyState` has one
  use (`plan_view.zig:1098`). Examples: `files_view.zig:333,393` "No project files found",
  `crumb_menu.zig:309` "No workers", `app.zig:4583` "No worker open",
  `diff_view.zig:1403-1410,2291`.
- Rule: D8 (empty names the next action; one component).
- Not all 78 are empty states (some are toasts or notes). The lane lists the list and page
  cases first.
- Fix: `EmptyState` (icon, title, text, one action) for each list and page; a compact variant
  for menus ("No workers").
- Size / lane: M / UA5.

### W4 Minor: copies of kit widgets drawn by hand

Referenced, not repeated: Q8 L5 (lists), L7 (menus), L8 (tooltip, dialog, toast), L15 (delete).
New, with no lane yet (details and users in `kit-gaps.md`):

- "Copy" then "Copied": `timeline_view.zig:5794,6544,7190,8407`, `toasts.zig:660-661`; kit
  `Clipboard` has 0 uses.
- Loading glyph by hand (`.loader_circle`): `pull_requests_view.zig:95,150,292,420`,
  `diff_view.zig:1739`; kit `Spinner` has 0 uses.
- Settings controls: `settings_controls.zig:78` `stepper`, `:126` `text_button`, `:195`
  `select` (1, 26 and 12 calls); kit `NumberInput` 0 uses, `Select` 1 use, `Button` 185 uses.
- Segmented control: old `ymui.segmented`, 13 calls (`SettingsPages.zig:246,265,293,501,535,905`,
  `settings_window.zig` 3, `SandboxView.zig` 3, `settings_plugins.zig` 1).
- Rule: D11.

## Checked and not checked

| Area | State |
|---|---|
| Settings: Checks page | Read in full (`CodeChecks.zig`, `kit/settings_row.zig`, `kit/toggle.zig`). S1, S2, S4, S7, S8. |
| Settings: window, header, size | Read (`app.zig:3280-3324`, `settings_window.zig:48-168,397-696,999-1048`, `kit/dialog.zig:1-130`). S3, S5, S6. |
| Settings: other pages | Scanned for a row in a row (only `CodeChecks.zig:330`), for empty switch labels, for column width. Not read line by line. |
| Chat, markdown, file view | Structure only (W1). No pixel check. |
| Menus, palette, sidebar, diff, files, toasts | Scans only (W2 to W4). |
| Contrast, focus rings, motion | Not checked: these need a rendered frame. |
| Keyboard pass | Not checked. |
| TUI | Not checked. |

## Fix lanes of this audit

The ordered list with the kit lanes is in `lanes.md`.

| Lane | Findings | Files | Exit check |
|---|---|---|---|
| UA1 Checks rows | S1, S2, S7, S8 | `ui/app/CodeChecks.zig`, `ui/app/InstallSkills.zig`, `ui/ymui/kit/settings_row.zig`, their tests, `docs/ymui-kit.md` | The rect test of S1 and the kit test of S2, red then green |
| UA2 Settings size | S3, S5, S6 | `ui/ymui/kit/dialog.zig`, `ui/app/app.zig` (the dialog call), `ui/app/settings_window.zig`, client state, tests | The drag, reopen, default and clamp test of S3 |
| UA3 Switch names | S4 | `ui/ymui/kit/settings_row.zig` or `kit/toggle.zig`, one test | Label of a row switch in the frame record |
| UA4 Lint for raw sizes | W2 | `tools/ui_lint.zig`, `tools/ui_lint_allow.zon`, `ui/app/mention_chips.zig` | `zig build ui_lint` fails on a new raw size |
| UA5 Empty states | W3 | `ui/ymui/kit/empty_state.zig`, the list and page screens | Each list: empty frame has `EmptyState` and one action |
