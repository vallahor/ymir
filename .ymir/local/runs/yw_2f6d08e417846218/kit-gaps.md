# Kit gaps: missing components and duplicate widgets (2026-12-05)

Base: main `b5e6220d7`. Compared: the gpui-kit list in
`.ymir/local/runs/yw_88e22042139d1b59/kit-spec.md` section 3b (80 pages of
`longbridge/gpui-kit@59d2accb`), `ui/ymui`, `ui/ymui/kit`, and the uses in `ui/app`.

How the uses were counted: references `ymui.<Name>`, `components.<Name>` or `kit.<Name>` in the
non-test files of `ui/app`. `docs/ymui-kit.md` counts calls `<Name>.<fn>(`, so its numbers are
larger for a component that a file imports under a short name. 0 means that no screen uses the component.

## 1. The main gap: the kit has the component, the app does not use it

`ui/ymui` has a file for almost every gpui-kit page. Most of these files are old begin/end
widgets that only the gallery uses (`docs/ymui-kit.md`, "Old widgets that stay for now"). The
app screens draw the same widgets by hand. So the user sees the hand-drawn copy, and a fix in
the kit file changes nothing on screen.

Components with 0 uses in `ui/app`: `alert`, `attachments`, `avatars`, `badges`, `bubble`,
`calendars`, `carousels`, `Card`, `Clipboard`, `Collapsible`, `DataTable`, `diffs`, `docks`,
`editors`, `Field`, `Form`, `InputGroup`, `lists`, `markers`, `Menu`, `message`, `NumberInput`,
`pages`, `Popover`, `popover`, `progress`, `questionnaires`, `RadioGroup`, `ratings`,
`SettingsPage`, `shimmer`, `sidebar`, `skeletons`, `Spinner`, `split`, `steppers`, `Tabs`,
`tags`, `TextBlock` / `text_view`, `toolbar`, `Toasts` / `ToastHost`, `toggles`, `trees`.
`Select` has 1 use.

## 2. Duplicates that must become one component

Ordered by what the user sees most. "Lane" is the lane that would do it: an L id is an existing
lane of `docs/design/ymui-phase2.md` Q8; a K id is new (see `lanes.md`).

| Component | Copies today | Users today | Lane |
|---|---|---|---|
| **Markdown** (gpui-kit TextView) | (a) chat: `ui/app/timeline_view.zig` draws, `ui/app/markdown.zig` parses. (b) file view: `ui/app/MarkdownPreview.zig` wraps a whole `timeline_view.View` with `.document = true` (20 uses of `document` in `timeline_view.zig`). (c) `ui/ymui/text_view.zig`: 0 app uses. | Chat replies and thinking; `files_view.zig:157,249,763` (preview); `CleanupDialog`, `Continuation`, `EndSession`, `QuitDialog`, `ask`, `ask_card`, `card`, `Images`, `ImagePipeline`, `PathCache` (helpers of `markdown.zig`) | **K1** (L): one `kit/Markdown`: source text in, blocks out; options for selection, links, code-block actions, rich blocks, clamp, document mode (page inset, no chat footer). The chat and the file view call it; `MarkdownPreview.zig` keeps only the Preview/Source switch; the `document` branches leave `timeline_view.zig`; `text_view.zig` is merged or deleted. L5 (scroll) and L12 (timeline) own the same files: K1 runs after them or takes their part. |
| **Select** (Select, Combobox) | `ui/ymui/kit/select.zig` (1 use); `ui/app/settings_controls.zig:195` `select` + `:412` `select_placement` (12 calls: `settings_window.zig` 5, `WorkerProfiles.zig` 4, `SettingsPages.zig`, `settings_themes.zig`, `thinking_levels.zig`); font and profile menus `FontSettings.zig:248` and `WorkerProfiles.zig:743` (`draw_menu`) | Settings pages, Appearance fonts, Workers profiles, model selects (`settings_window.zig:1869` `model_select`) | **K2** (M): all selects on `kit/Select` (searchable = combobox); delete the three copies |
| **NumberInput / stepper** | `ui/ymui/number_input.zig` (0 uses); `settings_controls.zig:78` `stepper` (1 call, `SettingsPages.zig`) | Settings number rows | **K2** |
| **Button in Settings** | `kit/button.zig`; `settings_controls.zig:126` `text_button` (26 calls) | `StoragePage.zig` 7, `InstallSkills.zig` 5, `WorkerProfiles.zig` 4, `settings_pool.zig` 4, `SettingsPages.zig` 3, `settings_window.zig` 2, `SandboxView.zig` 1 | **K2** |
| **Segmented / toggle group** | old `ymui.segmented` (`component.zig`), 13 calls; `ui/ymui/toggle.zig:73` `toggle_group` (0 uses) | `SettingsPages.zig:246,265,293,501,535,905`, `settings_window.zig` 3, `SandboxView.zig` 3, `settings_plugins.zig` 1 | **K3** (S): one `kit/Segmented`; move the 13 calls; remove the old function |
| **Menu, context menu** | `ui/ymui/menu.zig`; `ctx_menu.zig`, `field_menu.zig`, `skills_menu.zig`, `crumb_menu.zig`, `status_more.zig`, `slash_menu.zig` | Session, project, file and tab menus; footer menus | L7 (exists) |
| **List rows** | old `ymui.list_item` 26 calls (`sidebar.zig` 10, `diff_view.zig` 5, `files_view.zig` 4, `skills_menu.zig` 3, and 1 each in `plan_view.zig`, `grammar_card.zig`, `ctx_menu.zig`, `card.zig`); `kit/list_row.zig` (1 use), `kit/side_row.zig` (28 uses) | Sidebar, diff file list, file tree, skills | L5 (exists) |
| **Copy feedback** (Clipboard) | `kit/clipboard.zig` (0 uses); by hand in `timeline_view.zig:5794,6544,7190,8407`, `toasts.zig:660-661` | Message footer, code block, tool output, error toast | **K4** (S) |
| **Spinner** | `kit/spinner.zig` (0 uses); `.loader_circle` by hand in `pull_requests_view.zig:95,150,292,420`, `diff_view.zig:1739` | Pull requests, diff refresh | **K4** |
| **Empty state** | `kit/empty_state.zig` (1 use); 78 literal "No ..." texts | Files, diff, crumbs, workers, plan | UA5 (`audit-1205.md` W3) |
| **Toast / notification** | `ui/ymui/toast_host.zig` (0 uses); `ui/app/toasts.zig` (922 lines) with `kit/toast_card.zig` | All notices | L8 (exists) |
| **Dialog** | `kit/dialog.zig` (5 callers); confirm cards in `ui/app/card.zig` (717 lines) | Cleanup, End session, Layout, Quit, Settings; ask and confirm cards | L8 (exists); AlertDialog below |
| **Settings page** (rail, search, groups) | `kit/settings_page.zig` (0 uses); `ui/app/settings_window.zig` (2265 lines: `NavRow`, `search_field`, `pages`, `results`) | Settings | **K5** (L), after UA1 and UA2 |
| **Command palette** | `ui/ymui/command_palette.zig` (0 uses); `ui/app/palette.zig` (3633 lines), `slash_menu.zig`, `mention.zig` popup | Cmd+K, model and access popups, slash, mention | L9 (exists) |
| **Tree** | `ui/ymui/tree.zig` (0 uses); `ui/app/files_view.zig` | Files | L5, then a tree lane (K6) |
| **Sidebar** | `ui/ymui/sidebar.zig` (0 uses); `ui/app/sidebar.zig` (4197 lines) | Sessions and projects | K6 (L) |
| **Diff** | `ui/ymui/diff.zig` (0 uses); `ui/app/diff_view.zig`, `diff_body.zig` | Changes | L13 (exists) |
| **Message, Bubble, Marker, Attachment, MessageScroller** | `ui/ymui/{message,bubble,marker,attachment,message_scroller}.zig` (0 uses); `timeline_view.zig`, composer chips | Chat | L12 (exists) takes the timeline; the kit files are then used or deleted (L15) |
| **Dock, Split, TitleBar, StatusBar, Toolbar** | `ui/ymui/{dock,split,title_bar,status_bar,toolbar}.zig` (0 uses); `frame_layout.zig`, `title_strip.zig`, `status.zig`, the diff toolbar | App frame | L10 (exists) |

## 3. What the kit does not have

Checked by name in the non-test files of `ui/ymui`. Almost every page of kit-spec 3b has a
file. These are the real gaps:

| Missing | kit-spec | Would be used by | Lane |
|---|---|---|---|
| Markdown as one kit component | TextView (`text_view.zig` exists with 0 uses; the draw code that the app uses is in `ui/app/timeline_view.zig`) | Chat, file preview, dialogs, cards | K1 |
| Resizable dialog | Not in kit-spec (Sheet lists "resizable"); `kit/dialog.zig` has no resize | Settings (audit S3) | UA2 |
| Dependent (child) settings row | Not in `kit/settings_row.zig` | Checks, Skills (audit S2) | UA1 |
| Segmented control in element form | Toggle (toggle group): only the old `toggle.zig:73` and `component.segmented` | 13 call sites in Settings | K3 |
| Label with highlight ranges | Label (`label_highlight`): only `text_view.zig:55` has `highlights` | Search hits in Settings, the palette, the file finder | K2 or L9 |
| Closable tag in element form | Tag: only the old `badge.zig:67` `tag` | Skill chips, mention chips | K4 |

The kit has these, and no screen uses them (a gap of use, not of the kit):

| Component | Where | Copies drawn by the app | Lane |
|---|---|---|---|
| `AlertDialog` | `ui/ymui/kit/dialog.zig:170` (0 uses) | The confirm cards of `ui/app/card.zig`; the "Restore defaults" confirm (`settings_window.zig:717`) | L8 |
| Group frame (GroupBox) | `Card.variant(.group)`, `ui/ymui/kit/card.zig:22` (`Card`: 0 uses) | Settings groups; `kit/settings_page.zig:42` has its own `plain` / `surface` variant | K5 |
| Focus trap | Trap groups of `ui/ymui/focus.zig`, taken by a layer (`context.zig:993-1018`) | None found; not checked for each app popup | L8, L9 |

Present but old API or gallery only (they need the element form in `ui/ymui/kit/` before a
screen uses them): accordion (in `kit/collapsible.zig`), combobox (in `kit/select.zig`),
dropdown button and context menu (`menu.zig`), hover card (`popover.zig`), progress ring
(`progress.zig`), range slider (`slider.zig`), toggle group (`toggle.zig`), description list,
and the pages with no screen in `ui/app` today (calendar, rating, carousel, questionnaire,
stepper, avatar, grid layout and the like): no lane until a screen needs one.

## 4. Rule for the lanes

From `docs/ymui-kit.md` and K4 of the skill: a kit component replaces its copies in the same
lane. All callers move, the old code goes, the frame record of each call site is the same
before and after (K5), or the difference has a cited reason. A lane that only adds a kit file
and leaves the copy on screen is not done.
