# Lanes for main to start (2026-12-05)

Base: main `b5e6220d7`. One topic each, 25 to 60 turns, ordered by user value. Each lane starts
with a frame test that fails (D12 of the `ymir-ui` skill) and ends with that test green,
`zig build check -Dgui`, its `-Dfilter` tests and `zig fmt`. Each lane loads `ymir-ui` (a UI
worker) and reads `docs/ymui-style-guide.md`.

Findings: `audit-1205.md` (S and W ids). Components: `kit-gaps.md`. The Q8 lanes L1 to L15 of
`docs/design/ymui-phase2.md` keep their own order; the conflicts with them are named here.
None of these lanes changes policy, sandbox or trust code, so none needs an independent review.
A capture of a changed screen needs the user's approval (rules V1 to V4).

| # | Lane | Size | After |
|---|---|---|---|
| 1 | UA1 Checks rows and the dependent row | S | - |
| 2 | UA2 Resizable Settings window | M | a recorded decision; UA1 (same test file) |
| 3 | UA3 Accessible names of row switches | S | UA1 |
| 4 | K1a Markdown component, chat first | L | agree with Q8 L5 and L12 |
| 5 | K1b Markdown component in the file view and dialogs | M | K1a |
| 6 | K2 Settings controls on the kit (Select, NumberInput, Button) | M | UA1 |
| 7 | UA5 Empty, loading and error cases | M | - |
| 8 | UA4 Lint: raw sizes cannot grow | S | - |
| 9 | K3 One segmented control | S | K2 |
| 10 | K4 Clipboard, Spinner, Tag | S | - |
| 11 | K5 Settings on the kit `SettingsPage` | L | UA1, UA2, K2 |
| 12 | K6 Sidebar and file tree on the kit | L | Q8 L5 |

Lanes 1, 4, 7, 8 and 10 own different files: they can run together.

## 1. UA1 Checks rows and the dependent row (S)

- User value: the fault that the user reported on 2026-12-05. Switches at one x; "Format X
  files" below its check.
- Findings: S1, S2, S7, S8.
- Files: `ui/app/CodeChecks.zig`, `ui/app/InstallSkills.zig` (the skills of a group),
  `ui/ymui/kit/settings_row.zig`, `ui/ymui/settings_kit_test.zig`,
  `ui/app/settings_window_test.zig`, `ui/ymui/gallery_kit.zig` (one gallery entry),
  `docs/ymui-kit.md` (one row).
- First deliverable: the rect test of S1, red on main: equal `x + width` of `ck_on_go`,
  `ck_on_rust`, `ck_on_typescript`, `ck_fmt_go`, `ck_srv_gopls`; the format row starts at or
  below the bottom of its check row.
- Then: close each row before the next; `SettingsRow.child(true)` (text inset `xl`, same
  control column); an error in a test frame for a row opened in a row; disabled switches
  while `checks.json` loads; tokens for the raw numbers of `settings_row.zig` with an
  unchanged frame record (K5).
- Exit: the tests above green at 1280 and at a narrow width, s1 and s2. A capture pair of the
  Checks page for the user.

## 2. UA2 Resizable Settings window (M)

- User value: the request of 2026-12-05: resize, a saved size, "back to default size".
- Findings: S3, S5, S6.
- Before the lane: main records one decision that replaces "Settings take the whole window"
  (lessons 191 and 204 and the request of 2026-12-05), and answers two points: (a) "window" is
  the modal inside the app window, not a second OS window; (b) in a very wide Settings, the
  rows fill the width or stop at a cap.
- Files: `ui/ymui/kit/dialog.zig` (`resizable(&size)`), its kit test, `ui/app/app.zig` (the
  Settings dialog call only, `:3299-3303`), `ui/app/settings_window.zig` (`Sizes.of`, the
  header), `ui/app/SettingsPages.zig` (`ClientSettings`), `ui/gui/state.zig`,
  `ui/gui/state_bridge.zig`, `ui/app/settings_window_test.zig`, the gallery entry.
- First deliverable: a kit test, red: a drag of the corner handle by (+100, +50) changes the
  caller's size by that, inside the limits.
- Exit: the test of S3 (drag, close and reopen, "Default size", clamp of a saved size larger
  than the frame); the header clears the window controls in a narrow frame (S5); one width rule
  for all pages (S6). Captures for the user: default, small, large, with the "Default size"
  action visible.
- Conflict: Q8 L8 moves `dialog.zig` to `kit/Dialog.zig`; Q8 L9 owns `app.zig` popups. Run
  before them, or give them the acceptance "resize, saved size, default action stay".

## 3. UA3 Accessible names of row switches (S)

- User value: a screen reader and the tests can name 23 switches that have no name today.
- Finding: S4.
- Files: `ui/ymui/kit/settings_row.zig`, `ui/ymui/kit/toggle.zig`, one kit test. No change at
  the 23 call sites if the row gives its title to a control with an empty label.
- First deliverable: a frame test, red: the switch of a row titled "Shadows" has the label
  "Shadows".
- Exit: that test; `Toggle.draw(ctx, @src(), "", ...)` outside a row is an error in a test
  frame.

## 4. K1a Markdown component, chat first (L)

- User value: the user's example of 2026-12-05: one markdown component for the chat and the
  file view, extended, not two.
- Finding: W1. Component: `kit-gaps.md`, "Markdown".
- Files: new `ui/ymui/kit/markdown.zig` (blocks, inline spans, code fence with Copy, tables,
  links, selection hooks), `ui/app/markdown.zig` (the parser moves or is imported),
  `ui/app/timeline_view.zig` (the reply body calls the component), kit test, gallery entry,
  `docs/ymui-kit.md`.
- First deliverable: the frame record of one long reply (headings, list, quote, fence, table)
  from the chat on main, at s1 and s2. The component must give the same record (K5).
- Exit: chat replies draw through the component; the record is the same; `zig build
  bench_elements -Doptimize=ReleaseFast -- 100 200` with 0 allocations per frame (K6).
- Conflict: Q8 L12 owns `timeline_view.zig` and L5 names `MarkdownPreview.zig`. Main gives
  the reply-body part to K1a, or runs K1a after L12.
- If 60 turns do not hold: stop after the block and inline draw code; selection and rich
  blocks go to K1b.

## 5. K1b Markdown component in the file view and dialogs (M)

- Files: `ui/app/MarkdownPreview.zig` (keeps only Preview / Source and the scroll),
  `ui/app/files_view.zig`, `ui/app/timeline_view.zig` (the 20 `document` uses go),
  `ui/ymui/text_view.zig` (merged in or deleted), `ui/app/{CleanupDialog,Continuation,
  EndSession,QuitDialog,ask,ask_card,card}.zig` where they draw markdown.
- First deliverable: the frame record of the file preview of one `.md` file on main.
- Exit: `document` has 0 uses in `timeline_view.zig`; `text_view` has one implementation or
  none; the records are the same or each difference has a cited reason.

## 6. K2 Settings controls on the kit (M)

- User value: one select, one number field and one button in Settings, with the kit states
  (focus ring, disabled, keyboard).
- Finding: W4. Files: `ui/app/settings_controls.zig` (`stepper`, `text_button`, `select`,
  `select_placement` go), their 39 call sites (`StoragePage`, `InstallSkills`,
  `WorkerProfiles`, `settings_pool`, `SettingsPages`, `settings_window`, `SandboxView`,
  `settings_themes`, `thinking_levels`), `FontSettings.zig` and `WorkerProfiles.zig`
  (`draw_menu`), `ui/ymui/kit/select.zig`, `ui/ymui/number_input.zig`.
- First deliverable: frame records of one page with each control (General, Workers) on main.
- Exit: the three functions and the two `draw_menu` copies are gone; `zig build ui_lint`
  counts go down in the same commit.
- Conflict: 1204 lane U1 (list inset) touched the same selects; keep A11.

## 7. UA5 Empty, loading and error cases (M)

- User value: a list says why it is empty and what to do; "loading" is not "none".
- Finding: W3. Files: `ui/ymui/kit/empty_state.zig` (a compact variant for menus), then the
  list and page screens, in this order: `files_view.zig`, `diff_view.zig`, `crumb_menu.zig`,
  `app.zig:4583`, `pull_requests_view.zig`, `git_panel.zig`, `sidebar_card.zig`.
- First deliverable: the list of the 78 texts, each marked list / page / toast / note. Only
  list and page cases change.
- Exit: each changed list has a frame test for empty and for loading. A changed text is a
  model-visible or user-visible text change: update its test in the same commit and name it.

## 8. UA4 Lint: raw sizes cannot grow (S)

- User value: the rules are the default without a reviewer: a new raw number fails the check.
- Finding: W2. Files: `tools/ui_lint.zig`, `tools/ui_lint_allow.zon`,
  `ui/app/mention_chips.zig:803` (the 440 that does not scale).
- First deliverable: a lint test, red: a file with `.fixed = 14 * scale` over its allowed
  count fails.
- Exit: `zig build ui_lint` counts `[0-9]+ \* scale` and `.fixed = [0-9]` per file of
  `ui/app`, with today's counts in the allow file (240 and 15 in total). A count may only go
  down.

## 9. K3 One segmented control (S)

- Files: new `ui/ymui/kit/segmented.zig`, the 13 calls (`SettingsPages.zig` 6,
  `settings_window.zig` 3, `SandboxView.zig` 3, `settings_plugins.zig` 1),
  `ui/ymui/component.zig` (`segmented` goes), `ui/ymui/gallery_kit.zig:331`, gallery entry,
  `docs/ymui-kit.md`.
- First deliverable: the frame record of the Chat page rows with a segmented control on main.
- Exit: `component.segmented` has 0 uses; the records are the same.

## 10. K4 Clipboard, Spinner, Tag (S)

- Files: the hand-drawn "Copy" / "Copied" of `timeline_view.zig:5794,6544,7190,8407` and
  `toasts.zig:660-661` move to `Clipboard`; the `.loader_circle` of
  `pull_requests_view.zig:95,150,292,420` and `diff_view.zig:1739` move to `Spinner` (or
  `IconButton.loading`); a closable `Tag` in `ui/ymui/kit/` for the skill and mention chips.
- Conflict: Q8 L12 owns `timeline_view.zig`. Do the toasts and pull requests part first.
- Exit: the feedback time of Copy is the same in all places (one implementation); records
  the same or with a cited reason (A8 fixes the footer spacing).

## 11. K5 Settings on the kit `SettingsPage` (L)

- Files: `ui/app/settings_window.zig` (rail, search, pages, results), `ui/ymui/kit/
  settings_page.zig` (0 users today), `Card.variant(.group)` for groups.
- After UA1, UA2 and K2, so that it moves a correct screen.
- Exit: the rail, the search and the page body come from the kit; the Settings tests are
  green with no weaker assertion.

## 12. K6 Sidebar and file tree on the kit (L)

- Files: `ui/app/sidebar.zig` (10 old `list_item` calls), `ui/app/files_view.zig`,
  `ui/ymui/tree.zig`, `ui/ymui/sidebar.zig` (0 users today).
- After Q8 L5 (lists). Lowest value for the user today: no reported fault.
