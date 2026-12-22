# GUI audit: the kit and the test method

Scope: Titan (`ui/ymui/titan/`), the app components (`ui/app/components/`), their use in `ui/app`, the
Rune kit as a reference for method, and the test harness. Base commit `014356a3`. Date 2026-12-22.

How to read this report:

- This area took no captures and built no GUI, by its brief. No finding is `proved`. Each finding is
  `unverified`, and the table gives the probe that settles it. The source evidence was read at the base
  commit.
- App paths are relative to `ui/app/`. Titan paths are relative to `ui/ymui/titan/`.
- Pixel values are logical px at density 1 and a 20 px line. They come from the source, not from a
  capture.
- No finding here is a gap of the fake server.

## 1. Result

The kit is wide, but the pages use a small part of it. Buttons, settings rows and text fields come from
the kit. Tab strips, find bars, meters, chips, small cards and rows are often drawn in the page. The
main reasons are:

1. A kit component exists, but no page uses it (`Tabs`, `Toolbar`, `InputGroup`, `Card`, `Popover`).
2. A kit component exists, but it is too weak for the page (`progress_bar` has no tick; `ListRow` has no
   columns).
3. The component is missing (find bar, status dot, stat tile, loading row).

## 2. Findings

| Id | Severity | Type | What the user sees | Steps | Evidence | Source | Status and probe |
|---|---|---|---|---|---|---|---|
| KIT-01 | broken | function | "Show more" below the commit list does nothing | Git panel, Commits tab, a repository with more commits than one page; click "Show more" | The result of `Button.draw` is discarded. The tag `git_commits_more` occurs in no other place in `ui/` | `pages/source_control/git_panel.zig:2146-2152` | unverified; click the tag, then expect a new commit row |
| KIT-02 | wrong | function | The branch name looks like a button, takes hover and focus, and does nothing | Git panel; click the branch chip | The result of `Button.draw` is discarded | `pages/source_control/git_panel.zig:1008-1013` | unverified; click `git_branch_chip`, compare the dump before and after |
| KIT-03 | broken | function | The session rename field has no caret. The arrow keys and Home/End do not move in the text, and a paste is ignored | Sidebar; rename a session; press Left, type a letter, then paste | The page edits a byte buffer from raw key events. It handles Escape, Enter, Backspace and printable keys only. It has no `text_field` role | `layouts/sidebar/sidebar.zig:3741-3800` | unverified; type `abc`, `key left`, type `X`; expected `abXc`, predicted `abcX` |
| KIT-04 | wrong | a11y | Small text buttons in tool output cannot be reached with Tab | Chat with a tool result; press Tab through the timeline | `interact` gets `.tab = null` on an element with the `button` role | `pages/chat/timeline/timeline_view.zig:11404-11425` | unverified; list the tab stops of the frame and look for the tag |
| KIT-05 | wrong | a11y | The actions button of an Oracle row shows on hover only and is not a tab stop | Sidebar with an Oracle row; use the keyboard only | `.tab = null`; the icon is drawn only when `show` is true; the box has no accessible label | `layouts/sidebar/sidebar.zig:4255-4270` | unverified; the row menu can have another key path, so check that first |
| KIT-06 | wrong | a11y | A screen reader does not hear which profiler tab is selected | Open the profiler; change the tab | The active tab changes `.variant` only. The kit reports `selected` from `.on` (`controls/kit_button.zig:154`, `ui/ymui/element.zig:302-305`) | `pages/profiler/profiler_view.zig:1164-1178` | unverified; query the tab node and read its selected state |
| KIT-07 | wrong | consistency | Tabs look and act in different ways: closable tabs, subtle buttons, filled buttons | Compare the Git, Pull requests, Profiler and Terminal panes | Section 4.1. Each button in a hand-made strip is its own tab stop, and the strip code has no arrow keys | Section 4.1 | unverified; count the Tab presses to cross `git_tabs` (predicted 6, expected 1) |
| KIT-08 | wrong | consistency | Three find bars have different buttons, colors and order | Open find in chat, in a diff and in a terminal | Section 4.2. Chat uses the characters `↑`, `↓`, `×` with no tooltip; the others use icons with tooltips | `pages/chat/timeline/timeline_find.zig:228-281` | unverified; capture the three bars side by side |
| KIT-09 | wrong | a11y | A screen reader can read the find buttons in chat as "multiplication sign" or "up arrow" | Chat find; focus the buttons | The visible label is the only name given (D7) | `pages/chat/timeline/timeline_find.zig:253-280` | unverified; read the names of `find_previous`, `find_next` and `find_close` |
| KIT-10 | wrong | state | A diff with no patches shows one faint line and no next action | Open the diff page with no recorded patches | D8 asks for `EmptyState` with the next action | `pages/diff/diff_view.zig:4164-4167` | unverified; capture the empty diff |
| KIT-11 | polish | state | Empty views have four different layouts | Compare chat, diff, profiler and pull requests | Section 4.3 | Section 4.3 | unverified; capture the four states |
| KIT-12 | polish | spacing | The loading row has a different inset in Git and in Files | Open both while they load | Padding: Git 4 px (`.sm`), Files 8 px (`.md`). Expected: one value; use `Space.md` | `pages/source_control/git_panel.zig:978-991`, `pages/files/files_view.zig:410-418` | unverified; measure `x` of the spinner in both panes |
| KIT-13 | polish | consistency | Usage bars have different heights | Compare the three bars in the source column | Track height: 4 px (`Space.sm`) in `draw_meter`, 6 px in `draw_bar` and `draw_cost_bar`. The 6 px has no spacing token (D1); it needs a named progress-size token | `pages/usage/usage_view.zig:185`, `:341`; `layouts/status/status.zig:1526` | unverified; measure the three tracks at s1 and s2 |
| KIT-14 | wrong | a11y | Usage and cost bars have no progress role | Read the usage popover with a screen reader | The bars are canvas rectangles. `progress_bar` sets the `progress` role (`content/progress.zig:71`); these three functions set none | same as KIT-13 | unverified; the text beside the bar can carry the value, so query the whole row |
| KIT-15 | polish | consistency | No effect for the user now; the kit has two layers of status components and the app uses neither | none | `ActionRow` and `StatusBadge` have no page that calls them. `StatusCard` is used only by the preview page | `components/action_row.zig`, `components/status_badge.zig`, `pages/status_preview.zig:40` | unverified as a fault; decide to adopt or delete them |

## 3. Component call sites

Method: a text scan of non-test code in `ui/app` for `titan.X`, `titan.components.X` and `kit.X`, plus the
uses of a file-local alias. Each place is `file:first line`, then the number of uses in that file. A count
includes type and option names (for example `Button.Variant`), so it is an upper limit for drawn controls.

| Component | Defined in | Uses | Files | Call sites |
|---|---|---|---|---|
| Button | `controls/kit_button.zig` | 236 | 49 | `app.zig:2649` x4, `layouts/overlays/CleanupDialog.zig:786` x3, `layouts/overlays/EndSession.zig:195` x2, `layouts/overlays/ImagePreview.zig:140` x3, `layouts/overlays/InstallSkills.zig:343` x7, `layouts/overlays/QuitDialog.zig:449`, `layouts/overlays/card.zig:475` x4, `layouts/overlays/dialogs.zig:297`, `layouts/overlays/grammar_card.zig:442` x2, `layouts/overlays/palette.zig:2732`, `layouts/overlays/quick_switcher.zig:615`, `layouts/shell/HostStatus.zig:97` x3, `layouts/shell/LayoutDialog.zig:133` x2, `layouts/sidebar/sidebar.zig:5533`, `layouts/status/status.zig:1238` x3, `layouts/status/status_more.zig:949`, `pages/chat/Continuation.zig:193`, `pages/chat/ask/ask_card.zig:1164` x10, `pages/chat/composer/queue.zig:1400`, `pages/chat/timeline/MarkdownPreview.zig:91`, `pages/chat/timeline/rich_block_view.zig:249` x2, `pages/chat/timeline/timeline_find.zig:255` x3, `pages/chat/timeline/timeline_layout.zig:88` x6, `pages/chat/timeline/timeline_view.zig:8186` x4, `pages/chat/timeline/workflow_opening.zig:747`, `pages/diff/diff_body.zig:808` x4, `pages/diff/diff_view.zig:2374`, `pages/files/files_view.zig:475`, `pages/plan/plan_view.zig:1125` x2, `pages/profiler/profiler_view.zig:543` x2, `pages/settings/SandboxView.zig:1619` x7, `pages/settings/SettingsPages.zig:632` x3, `pages/settings/StoragePage.zig:170` x7, `pages/settings/SubagentProfiles.zig:310` x4, `pages/settings/model_prices.zig:281` x2, `pages/settings/settings_about.zig:194`, `pages/settings/settings_fff.zig:131` x2, `pages/settings/settings_github.zig:29` x2, `pages/settings/settings_plugins.zig:271` x3, `pages/settings/settings_pool.zig:395` x12, `pages/settings/settings_providers.zig:905` x16, `pages/settings/settings_themes.zig:85` x4, `pages/settings/settings_window.zig:88` x5, `pages/settings/spacing_settings.zig:123` x2, `pages/source_control/git_panel.zig:1008` x52, `pages/source_control/jj_panel.zig:512` x12, `pages/source_control/pull_requests_view.zig:26` x9, `pages/start/start_view.zig:550` x11, `pages/usage/UsagePage.zig:2327` x4 |
| SettingsRow | `shell/settings_row.zig` | 233 | 20 | `layouts/overlays/InstallSkills.zig:320` x6, `layouts/status/thinking_levels.zig:348` x6, `pages/settings/FontSettings.zig:159` x2, `pages/settings/SandboxView.zig:1433` x32, `pages/settings/SettingsPages.zig:202` x60, `pages/settings/StoragePage.zig:230` x6, `pages/settings/SubagentProfiles.zig:418` x16, `pages/settings/model_prices.zig:270` x2, `pages/settings/settings_about.zig:176` x10, `pages/settings/settings_controls.zig:13` x2, `pages/settings/settings_fff.zig:112` x2, `pages/settings/settings_keyboard.zig:98` x2, `pages/settings/settings_plugins.zig:240` x6, `pages/settings/settings_pool.zig:517` x18, `pages/settings/settings_providers.zig:901` x24, `pages/settings/settings_themes.zig:147` x4, `pages/settings/settings_window.zig:94` x19, `pages/settings/spacing_settings.zig:81` x4, `pages/usage/UsagePage.zig:2355` x8, `services/CodeChecks.zig:275` x4 |
| Gap | `controls/gap.zig` | 110 | 15 | `layouts/overlays/palette.zig:1816` x3, `layouts/overlays/plan_popup.zig:974` x2, `layouts/shell/title_strip.zig:186` x2, `layouts/shell/toasts.zig:631`, `layouts/sidebar/sidebar.zig:2463` x28, `layouts/status/status.zig:1047` x7, `pages/chat/composer/queue.zig:992` x4, `pages/chat/subagents/subagent_activity.zig:693` x2, `pages/chat/timeline/timeline_layout.zig:576` x3, `pages/chat/timeline/timeline_view.zig:8201` x33, `pages/diff/diff_view.zig:2869` x10, `pages/files/files_view.zig:517`, `pages/usage/UsagePage.zig:1004` x9, `pages/usage/usage_view.zig:300` x4, `services/ImagePipeline.zig:1063` |
| TextField | `controls/text_field.zig` | 73 | 24 | `layouts/overlays/InstallSkills.zig:329` x2, `layouts/overlays/card.zig:370` x2, `layouts/overlays/field_menu.zig:124` x8, `layouts/overlays/palette.zig:1792` x4, `layouts/overlays/quick_switcher.zig:568` x2, `layouts/shell/LayoutDialog.zig:97` x2, `pages/chat/ask/ask_card.zig:1132` x2, `pages/chat/timeline/timeline_find.zig:240` x2, `pages/diff/diff_find.zig:266` x2, `pages/files/files_view.zig:100` x3, `pages/settings/FontSettings.zig:202`, `pages/settings/SandboxView.zig:1605` x4, `pages/settings/SettingsPages.zig:652` x2, `pages/settings/SubagentProfiles.zig:420` x3, `pages/settings/settings_plugins.zig:15` x2, `pages/settings/settings_pool.zig:17` x2, `pages/settings/settings_providers.zig:17` x5, `pages/settings/settings_window.zig:249` x3, `pages/settings/status_format_setting.zig:102` x2, `pages/source_control/git_panel.zig:1634` x6, `pages/source_control/jj_panel.zig:605` x2, `pages/start/start_view.zig:598` x8, `pages/terminal/TerminalTabs.zig:140` x2, `pages/usage/UsagePage.zig:2766` x2 |
| IconButton | `controls/icon_button.zig` | 71 | 19 | `layouts/overlays/QuitDialog.zig:368`, `layouts/overlays/palette.zig:2104`, `layouts/overlays/plan_popup.zig:784` x5, `layouts/overlays/quick_switcher.zig:582`, `layouts/shell/frame_layout.zig:79`, `layouts/shell/title_strip.zig:354`, `layouts/sidebar/sidebar.zig:135` x16, `pages/chat/composer/queue.zig:662` x5, `pages/chat/timeline/timeline_rail.zig:36` x2, `pages/chat/timeline/timeline_view.zig:7585` x3, `pages/diff/diff_body.zig:823`, `pages/diff/diff_find.zig:301`, `pages/diff/diff_view.zig:306` x18, `pages/files/files_view.zig:467` x4, `pages/settings/settings_window.zig:94`, `pages/settings/spacing_settings.zig:116` x2, `pages/source_control/pull_requests_view.zig:36` x2, `pages/terminal/TerminalTabs.zig:175`, `pages/usage/UsagePage.zig:535` x5 |
| Markdown | `content/markdown.zig` | 59 | 3 | `pages/chat/ask/ask_card.zig:2071`, `pages/chat/timeline/MarkdownPreview.zig:34` x3, `pages/chat/timeline/timeline_view.zig:4235` x55 |
| Tooltip | `overlays/tooltip.zig` | 58 | 19 | `app.zig:2648` x6, `layouts/overlays/ImagePreview.zig:280`, `layouts/overlays/plan_popup.zig:941` x3, `layouts/shell/HostStatus.zig:92`, `layouts/shell/crumb_menu.zig:379`, `layouts/shell/title_strip.zig:228`, `layouts/sidebar/sidebar.zig:3598` x5, `layouts/status/status.zig:756` x3, `layouts/status/status_more.zig:477` x3, `pages/chat/Continuation.zig:176`, `pages/chat/ask/ask_card.zig:1094` x7, `pages/chat/composer/composer.zig:1191` x6, `pages/chat/composer/queue.zig:1408`, `pages/chat/subagents/subagent_activity.zig:688` x3, `pages/chat/timeline/timeline_layout.zig:381` x2, `pages/chat/timeline/timeline_view.zig:7995` x9, `pages/diff/diff_view.zig:1178` x2, `pages/usage/UsagePage.zig:1423`, `services/ImagePipeline.zig:1124` x2 |
| SideRow | `shell/side_row.zig` | 42 | 2 | `layouts/sidebar/sidebar.zig:3094` x28, `pages/start/start_view.zig:513` x14 |
| Rule | `controls/rule.zig` | 38 | 9 | `layouts/overlays/palette.zig:2851` x3, `layouts/shell/crumb_menu.zig:362` x6, `layouts/status/status_more.zig:806` x12, `pages/chat/ask/ask_card.zig:753` x6, `pages/chat/composer/skills_menu.zig:531`, `pages/chat/timeline/timeline_view.zig:10271` x2, `pages/diff/diff_body.zig:1529`, `pages/plan/plan_view.zig:1038` x3, `pages/start/start_view.zig:523` x4 |
| Tab | `containers/Tab.zig` | 37 | 3 | `app.zig:5865` x5, `layouts/overlays/ImagePreview.zig:173` x2, `pages/diff/diff_view.zig:302` x30 |
| Toggle | `controls/kit_toggle.zig` | 33 | 10 | `layouts/overlays/InstallSkills.zig:453` x2, `pages/profiler/profiler_view.zig:531`, `pages/settings/SandboxView.zig:1559`, `pages/settings/SettingsPages.zig:204` x15, `pages/settings/SubagentProfiles.zig:833` x2, `pages/settings/settings_plugins.zig:279`, `pages/settings/settings_pool.zig:861` x2, `pages/settings/settings_window.zig:1470` x6, `pages/usage/UsagePage.zig:793`, `services/CodeChecks.zig:284` x2 |
| SectionHeader | `controls/section_header.zig` | 26 | 14 | `layouts/overlays/InstallSkills.zig:310`, `layouts/shell/toasts.zig:703`, `pages/requests/requests_view.zig:132`, `pages/settings/SandboxView.zig:1452` x3, `pages/settings/SettingsPages.zig:201` x5, `pages/settings/StoragePage.zig:181`, `pages/settings/SubagentProfiles.zig:269` x2, `pages/settings/settings_about.zig:170` x2, `pages/settings/settings_keyboard.zig:90`, `pages/settings/settings_pool.zig:413`, `pages/settings/settings_themes.zig:76`, `pages/settings/settings_window.zig:1162` x5, `pages/settings/spacing_settings.zig:30`, `services/CodeChecks.zig:257` |
| Label | `components.zig` | 23 | 5 | `app.zig:2647` x4, `layouts/shell/frame_layout.zig:878` x2, `pages/chat/timeline/timeline_layout.zig:379` x6, `pages/chat/timeline/workflow_opening.zig:481` x10, `pages/files/files_view.zig:724` |
| Select | `controls/select.zig` | 23 | 8 | `layouts/status/thinking_levels.zig:266`, `pages/settings/FontSettings.zig:206`, `pages/settings/SandboxView.zig:1595` x3, `pages/settings/SettingsPages.zig:278` x6, `pages/settings/SubagentProfiles.zig:631` x5, `pages/settings/settings_themes.zig:224`, `pages/settings/settings_window.zig:1558` x4, `pages/usage/UsagePage.zig:668` x2 |
| DiffStat | `content/diff_stat.zig` | 22 | 3 | `layouts/sidebar/sidebar_detail.zig:292` x2, `pages/chat/timeline/timeline_view.zig:10238` x8, `pages/diff/diff_view.zig:60` x12 |
| SettingsPage | `shell/settings_page.zig` | 20 | 1 | `pages/settings/settings_window.zig:140` x20 |
| Menu | `overlays/menu.zig` | 18 | 6 | `layouts/overlays/ImagePreview.zig:59`, `layouts/overlays/ctx_menu.zig:495`, `layouts/sidebar/sidebar.zig:4377` x2, `pages/chat/composer/prompt_footer.zig:173`, `pages/diff/diff_view.zig:1346` x11, `pages/files/files_view.zig:26` x2 |
| OverlayBar | `overlays/overlay_bar.zig` | 16 | 3 | `pages/chat/timeline/timeline_view.zig:8276` x8, `pages/diff/diff_view.zig:3630` x4, `pages/files/files_view.zig:902` x4 |
| Segmented | `controls/segmented.zig` | 16 | 5 | `layouts/status/status_more.zig:791`, `pages/settings/SandboxView.zig:1437` x6, `pages/settings/SettingsPages.zig:303` x7, `pages/settings/settings_plugins.zig:246`, `pages/settings/settings_window.zig:1802` |
| EmptyState | `content/empty_state.zig` | 15 | 6 | `app.zig:5779`, `layouts/shell/crumb_menu.zig:354`, `pages/files/files_view.zig:388` x3, `pages/plan/plan_view.zig:1098`, `pages/source_control/git_panel.zig:994` x7, `pages/usage/UsagePage.zig:801` x2 |
| CenterRow | `controls/center_row.zig` | 14 | 2 | `pages/source_control/git_panel.zig:1239` x13, `pages/source_control/jj_panel.zig:602` |
| Chevron | `controls/chevron.zig` | 14 | 6 | `layouts/sidebar/sidebar.zig:2400` x4, `pages/chat/ask/ask_card.zig:1102`, `pages/chat/timeline/timeline_view.zig:10288` x5, `pages/diff/diff_view.zig:4094` x2, `pages/files/files_view.zig:524`, `pages/source_control/git_panel.zig:1507` |
| Clipboard | `controls/clipboard.zig` | 14 | 4 | `layouts/shell/toasts.zig:673` x4, `layouts/status/status_more.zig:1003`, `pages/chat/timeline/timeline_view.zig:9768` x8, `pages/settings/settings_about.zig:180` |
| Editor | `controls/editor.zig` | 13 | 5 | `layouts/overlays/card.zig:380`, `layouts/overlays/field_menu.zig:147`, `pages/chat/ask/ask_card.zig:1694` x2, `pages/chat/composer/composer.zig:19` x7, `pages/diff/diff_body.zig:868` x2 |
| Icon | `components.zig` | 13 | 6 | `layouts/shell/tabs.zig:260`, `layouts/sidebar/sidebar.zig:3486` x2, `pages/chat/timeline/timeline_view.zig:9855` x4, `pages/chat/timeline/workflow_opening.zig:477` x2, `pages/diff/diff_view.zig:1250` x3, `pages/files/files_view.zig:715` |
| PageColumn | `controls/page_column.zig` | 12 | 6 | `layouts/overlays/InstallSkills.zig:572` x2, `pages/settings/SettingsPages.zig:1182` x2, `pages/settings/settings_pool.zig:934` x2, `pages/settings/settings_providers.zig:1539` x2, `pages/source_control/pull_requests_view.zig:365` x2, `pages/usage/UsagePage.zig:587` x2 |
| Dialog | `overlays/dialog.zig` | 11 | 8 | `app.zig:4177` x3, `layouts/overlays/CleanupDialog.zig:517`, `layouts/overlays/EndSession.zig:156`, `layouts/overlays/QuitDialog.zig:345`, `layouts/overlays/quick_switcher.zig:546`, `layouts/shell/LayoutDialog.zig:82`, `pages/settings/settings_window.zig:512`, `pages/usage/UsagePage.zig:2443` x2 |
| FoldEntry | `containers/fold_entry.zig` | 10 | 2 | `pages/source_control/git_panel.zig:1955` x6, `pages/source_control/jj_panel.zig:643` x4 |
| IconTile | `controls/icon_tile.zig` | 10 | 4 | `layouts/sidebar/sidebar.zig:3069` x5, `layouts/sidebar/sidebar_card.zig:1069`, `pages/chat/timeline/timeline_layout.zig:584`, `pages/chat/timeline/timeline_view.zig:10356` x3 |
| Picker | `controls/picker.zig` | 9 | 2 | `pages/chat/composer/composer.zig:1187` x2, `pages/diff/diff_view.zig:2619` x7 |
| ScrollArea | `layout/ScrollArea.zig` | 9 | 3 | `layouts/overlays/plan_popup.zig:1035` x3, `pages/chat/ask/ask_card.zig:911` x3, `pages/plan/plan_view.zig:1153` x3 |
| Checkbox | `controls/checkbox.zig` | 8 | 4 | `layouts/overlays/CleanupDialog.zig:618`, `layouts/overlays/QuitDialog.zig:409`, `pages/chat/ask/ask_card.zig:1746`, `pages/source_control/git_panel.zig:1294` x5 |
| DialogHeader | `overlays/dialog_header.zig` | 7 | 4 | `layouts/overlays/CleanupDialog.zig:538` x2, `layouts/overlays/EndSession.zig:166` x2, `layouts/shell/LayoutDialog.zig:91` x2, `pages/profiler/profiler_view.zig:490` |
| NumberInput | `controls/number_input.zig` | 7 | 1 | `pages/settings/SettingsPages.zig:21` x7 |
| Spinner | `content/spinner.zig` | 7 | 5 | `app.zig:5767`, `layouts/shell/crumb_menu.zig:345`, `pages/files/files_view.zig:416`, `pages/source_control/git_panel.zig:989`, `pages/source_control/pull_requests_view.zig:110` x3 |
| TabBody | `containers/tab_body.zig` | 7 | 2 | `pages/source_control/git_panel.zig:1233` x5, `pages/source_control/jj_panel.zig:597` x2 |
| ToastCard | `overlays/toast_card.zig` | 7 | 1 | `layouts/shell/toasts.zig:584` x7 |
| TextLink | `controls/text_link.zig` | 6 | 1 | `layouts/sidebar/sidebar.zig:3500` x6 |
| Tag | `content/tag.zig` | 5 | 4 | `layouts/status/status.zig:1598`, `pages/chat/ask/ask_card.zig:2309`, `pages/chat/composer/mention_chips.zig:621`, `services/Images.zig:799` x2 |
| cached | `layout.cached.cached` | 5 | 4 | `layouts/sidebar/sidebar.zig:3893`, `pages/chat/timeline/timeline_view.zig:6910` x2, `pages/diff/diff_body.zig:1277`, `pages/settings/settings_window.zig:283` |
| Badge | `content/kit_badge.zig` | 4 | 3 | `pages/chat/ask/ask_card.zig:1587`, `pages/chat/timeline/workflow_opening.zig:501` x2, `pages/requests/requests_view.zig:146` |
| ChoiceRow | `controls/choice_row.zig` | 4 | 1 | `layouts/shell/crumb_menu.zig:325` x4 |
| Collapsible | `containers/collapsible.zig` | 4 | 1 | `pages/settings/settings_about.zig:199` x4 |
| EditMenu | `overlays/edit_menu.zig` | 4 | 2 | `layouts/overlays/field_menu.zig:60` x3, `pages/terminal/TerminalTabs.zig:204` |
| StatusCard | `ui/app/components/` | 4 | 1 | `pages/status_preview.zig:16` x4 |
| TextLine | `controls/text_line.zig` | 4 | 1 | `layouts/overlays/palette.zig:1773` x4 |
| ShimmerLabel | `content/shimmer_label.zig` | 3 | 1 | `pages/chat/timeline/timeline_view.zig:7381` x3 |
| badges | `content.badges` | 3 | 3 | `pages/chat/timeline/workflow_opening.zig:18`, `pages/requests/requests_view.zig:112`, `pages/usage/UsagePage.zig:2381` |
| ContextMenu | `overlays/context_menu.zig` | 2 | 2 | `layouts/overlays/ctx_menu.zig:506`, `layouts/sidebar/sidebar.zig:4477` |
| FoldSummary | `containers/fold_summary.zig` | 2 | 1 | `layouts/sidebar/sidebar.zig:3686` x2 |
| KeyHint | `controls/key_hint.zig` | 2 | 2 | `pages/chat/ask/ask_card.zig:1685`, `pages/settings/settings_keyboard.zig:123` |
| ListRow | `containers/list_row.zig` | 2 | 2 | `pages/diff/diff_view.zig:4076`, `pages/requests/requests_view.zig:152` |
| ToastHost | `overlays/toast_host.zig` | 2 | 1 | `layouts/shell/toasts.zig:589` x2 |
| progress_bar | `content/progress.zig` | 2 | 2 | `layouts/status/status_more.zig:932`, `pages/usage/UsagePage.zig:2387` |
| table | `containers.table` | 2 | 1 | `pages/chat/timeline/rich_block_view.zig:1108` x2 |
| OptionRow | `controls/option_row.zig` | 1 | 1 | `pages/chat/ask/ask_card.zig:1568` |
| Slider | `controls/slider.zig` | 1 | 1 | `pages/settings/spacing_settings.zig:88` |
| color_picker | `controls/color_picker.zig` | 1 | 1 | `pages/settings/settings_themes.zig:153` |
| tooltip | `overlays.tooltip` | 1 | 1 | `pages/chat/timeline/timeline_view.zig:7581` |

### 3.1 Exported types with no use found in `ui/app`

`AlertDialog`, `ButtonBar`, `CachedKey`, `Card`, `DataTable`, `Field`, `Form`, `InputGroup`, `List`, `ListItem`, `MeasuredList`, `Popover`, `RadioGroup`, `RaisedCard`, `Tabs`, `Toasts`.

`Tabs`, `Card`, `Popover`, `InputGroup`, `Field`, `Form` and `ButtonBar` matter most: a page draws the same
thing by hand (section 4).

### 3.2 Export names with no use found by that name

`alert`, `attachments`, `avatars`, `breadcrumb_trails`, `bubble`, `calendars`, `carousels`, `chart`, `color_pickers`, `command_palettes`, `date_pickers`, `description_lists`, `dialog`, `diffs`, `docks`, `grid_layout`, `markers`, `message`, `message_scroller`, `otp_inputs`, `pages`, `plot`, `popover`, `progress`, `questionnaires`, `ratings`, `shimmer`, `sidebar`, `skeletons`, `split`, `status_bar`, `steppers`, `tags`, `time_fields`, `title_bar`, `toast_host`, `toggles`, `toolbar`, `trees`.

Do not delete from this list without a compile check. Some of these names are modules whose component is used
through another name (`dialog` and `Dialog`, `progress` and `progress_bar`, `toast_host` and `ToastHost`).
`plot` is used through an alias in `pages/chat/timeline/rich_block_view.zig:486-621`.

## 4. Hand-drawn pieces that repeat

### 4.1 Tab strips and one-of-N choices

| Copy | What it draws |
|---|---|
| `pages/source_control/git_panel.zig:1118` | six subtle compact buttons with `.on`; count in the label |
| `pages/source_control/pull_requests_view.zig:17` | open pull requests as subtle buttons; one close button for the strip |
| `pages/source_control/pull_requests_view.zig:165` | "Anyone / Mine / Review requested" |
| `pages/source_control/pull_requests_view.zig:182` | "Open / Closed / All" |
| `pages/source_control/pull_requests_view.zig:396` | "Summary / Timeline / Files" |
| `pages/profiler/profiler_view.zig:1164` | wide buttons; the active one is `.secondary` |
| `layouts/overlays/ImagePreview.zig:156` | kit `Tab` in a strip made by `diff_view.strip_begin` |

Replace with: `Tabs` (`containers/tabs.zig`) for views, `Segmented` (`controls/segmented.zig`) for the two
filters. Both are one focus stop. `Tabs` already has closable items, a menu, and a prefix and suffix slot.
Close the gap first: `Tab` (the closable pill) and `Tabs` are two implementations of one widget (D11).

### 4.2 Find bars

| Copy | Container | Gap | Buttons | "No results" |
|---|---|---|---|---|
| `pages/chat/timeline/timeline_find.zig:228` | row, one line high (20 px), no border | 4 px (`.sm`) | text `↑ ↓ ×`, no tooltip; disabled with no match | default text color |
| `pages/diff/diff_find.zig:226` | overlay card, 34 px high, focus border | card default | icons, tooltips | `danger` |
| `pages/terminal/TerminalTabs.zig:117` | row, focus border, `.card` radius | 2 px (`.xs`) | icons, tooltips | `danger` |

The diff and terminal copies share almost all their code. Missing component: `FindBar` (query, count,
previous, next, close). Build it on `InputGroup` and `IconButton`.

### 4.3 Empty, loading and error states

| Copy | State | Replace with |
|---|---|---|
| `pages/chat/timeline/timeline_view.zig:5753`, `:5774` | empty chat; centred by hand with two grow boxes per line | `EmptyState` |
| `pages/diff/diff_view.zig:4164` | "No recorded patches." | `EmptyState` with an action |
| `pages/profiler/profiler_view.zig:585` | empty and loading in one card | `EmptyState`; loading row |
| `pages/source_control/pull_requests_view.zig:99` | loading, empty and error with two actions | `EmptyState`, which has one action only: too weak |
| `pages/source_control/jj_panel.zig:477` | notice text in a padded box | `EmptyState` or a notice component |
| `pages/source_control/git_panel.zig:978` | spinner and text | missing: loading row |
| `pages/files/files_view.zig:410` | spinner and text | missing: loading row |

Extend `EmptyState` with a second action and a loading variant. That removes all seven copies.

### 4.4 Meters

Copies: `pages/usage/usage_view.zig:185`, `pages/usage/usage_view.zig:341`, `layouts/status/status.zig:1526`.
All three draw a track and a fill on a canvas, with a minimum fill as wide as the track is high.
`progress_bar` (`content/progress.zig:54`) is too weak: its options have no height and no tick mark.
Add both.

### 4.5 Chips

| Copy | Note |
|---|---|
| `pages/chat/ask/ask_card.zig:2276` | own hover fill, icon and label |
| `pages/chat/timeline/timeline_layout.zig:545` | image chips; raw sizes 8, 10 and 6 times the scale (D1) |

`pages/chat/composer/mention_chips.zig:613` already uses `Tag` and is the model to follow. `Tag` is too weak
for the other two: its options have no leading file icon and no maximum width. Add a leading slot.

### 4.6 Small buttons

| Copy | Replace with |
|---|---|
| `pages/chat/timeline/timeline_view.zig:11404` `text_button` | `TextLink`, or `Button` subtle and compact |
| `pages/chat/timeline/timeline_view.zig:9863` `icon_button_face` | `IconButton` |
| `layouts/sidebar/sidebar.zig:4255` `side_target_button` | `IconButton` |
| `layouts/status/status_more.zig:514` `draw_status_button` | `Button` compact |

`Button` accepts an external `interaction`, so a row can still read its action first (K2).

### 4.7 Cards and tiles

Each line draws its own box with the `.card` radius. The scan found 46 such places; the list has the ones that act as
a card, and the full list follows it:

- Profiler: `pages/profiler/profiler_view.zig:587`, `:626`, `:706`, `:779`, `:1065`, `:1481`.
- Workflow: `pages/chat/timeline/workflow_opening.zig:453`, `:643`, `:730`.
- Chat: `pages/chat/timeline/timeline_layout.zig:642`; `pages/chat/timeline/timeline_view.zig:8334`,
  `:11554`; `pages/chat/Continuation.zig:136`.
- Status popovers: `layouts/status/status.zig:1487`; `layouts/status/status_more.zig:769`, `:980`.
- Start page: `pages/start/start_view.zig:789`, `:811`.
- Other: `pages/source_control/git_panel.zig:1824`, `pages/settings/settings_window.zig:822`,
  `pages/diff/diff_view.zig:2960`, `app.zig:5191`.

All places: `app.zig`: 5191, 7371; `layouts/overlays/palette.zig`: 1658, 1722; `layouts/overlays/plan_popup.zig`: 913; `layouts/overlays/quick_switcher.zig`: 673, 674; `layouts/shell/frame_layout.zig`: 739, 751; `layouts/sidebar/sidebar_card.zig`: 818; `layouts/status/status.zig`: 1203, 1487; `layouts/status/status_more.zig`: 731, 769, 980; `pages/chat/Continuation.zig`: 136; `pages/chat/composer/mention_chips.zig`: 984; `pages/chat/composer/skills_menu.zig`: 477, 935; `pages/chat/composer/slash_menu.zig`: 263; `pages/chat/timeline/timeline_layout.zig`: 582, 642; `pages/chat/timeline/timeline_rail.zig`: 351; `pages/chat/timeline/timeline_view.zig`: 7575, 8334, 11554; `pages/chat/timeline/workflow_opening.zig`: 453, 643, 730; `pages/diff/diff_body.zig`: 785, 802, 859; `pages/diff/diff_find.zig`: 260; `pages/diff/diff_view.zig`: 2960; `pages/profiler/profiler_view.zig`: 587, 626, 706, 779, 1065, 1481; `pages/settings/settings_window.zig`: 822; `pages/source_control/git_panel.zig`: 1824; `pages/start/start_view.zig`: 789, 811; `pages/terminal/TerminalTabs.zig`: 136; `pages/usage/usage_view.zig`: 279.

Replace with `Card` (`containers/card.zig`). It has no page that uses it, so first check that its insets fit
the dense panes. The popovers need `Popover` or `Overlay.card`. The profiler tile (`:626`) needs a missing
component: a stat tile (name, value, note).

### 4.8 Dots

Copies: `layouts/shell/frame_layout.zig:795`, `pages/chat/timeline/timeline_view.zig:11479`,
`pages/profiler/profiler_view.zig:1285`. The sizes in that order: a parameter, 6 px, 8 px. Missing component:
`StatusDot` with a tone, a pulse and an accessible name.

### 4.9 Toolbars and section headers

- Toolbars: `pages/source_control/git_panel.zig:1001`, `pages/diff/diff_view.zig:2684`,
  `pages/chat/timeline/rich_block_view.zig:227`, `layouts/status/status_more.zig:547`. The kit `toolbar_begin`
  (`shell/toolbar.zig:51`) gives one tab stop and arrow keys, and no page uses it. It takes a list of commands;
  a slot for text between commands is needed for the Git bar.
- Headers with their own layout: `pages/chat/ask/ask_card.zig:1051`,
  `pages/chat/timeline/workflow_opening.zig:554`, `layouts/sidebar/sidebar.zig:2377`,
  `layouts/shell/crumb_menu.zig:490`. Compare each with `SectionHeader` before a change. Only their
  signatures were read, not a render.

### 4.10 Rows and other pointer targets out of the Tab order

`ListRow` has two uses. The places below call `interact` with `.tab = null` and draw the target themselves.
Most are list rows. This is correct when the list has one focus stop and arrow keys (palette, switcher); it is
a fault when no key reaches the target. Each place needs that check.

- `layouts/overlays/ImagePreview.zig`: 272
- `layouts/overlays/palette.zig`: 1739, 1935, 2326, 2883
- `layouts/overlays/quick_switcher.zig`: 664
- `layouts/shell/crumb_menu.zig`: 311, 365, 448, 475
- `layouts/sidebar/sidebar.zig`: 2393, 2428, 2939, 2982, 3010, 3052, 3616, 3622, 3628, 3700, 3706, 3922, 3929, 3943, 3996, 4257, 4713, 4765, 5033
- `layouts/sidebar/sidebar_card.zig`: 738
- `pages/chat/composer/composer.zig`: 1300, 2067, 2078
- `pages/chat/composer/mention_chips.zig`: 995
- `pages/chat/timeline/timeline_rail.zig`: 160
- `pages/chat/timeline/timeline_view.zig`: 7976, 9515, 9848, 10585, 10634, 10869, 11111, 11411, 11562, 11599
- `pages/source_control/pull_requests_view.zig`: 255
- `pages/start/start_view.zig`: 491, 529, 953, 1186
- `pages/usage/UsagePage.zig`: 1402
- `services/ImagePipeline.zig`: 1070, 1162
`ListRow` (`containers/list_row.zig`) is too weak: it is a box with a fill, insets and a click. It has no lead
column, title, detail, trailing column or hover action. These are the parts that D3 needs. Missing component:
a list with roving focus and rows with those slots.

### 4.11 Text fields

`layouts/sidebar/sidebar.zig:3741` is the only text editor found outside the kit. It is one copy, but it is
the worst case (KIT-03). Replace it with `TextField`.

## 5. Rune: the method

Source: <https://github.com/anomalyco/rune> at `f993510da38f8868e07899705e96abfc0dee1ae3`. The paths below are
in that repository. This section describes the method only.

### 5.1 How the kit is organised

| Idea | Citation | Compared with Titan |
|---|---|---|
| Behavior is a separate crate with no look and no tokens: roles, roving focus, placement, dismissal | `crates/rune-headless/src/lib.rs:1-7` | Titan has `base/`, but pages can skip it with raw `interact` |
| One roving-focus helper skips disabled items and has type-ahead | `crates/rune-headless/src/roving.rs:1-2` | `Tabs`, `Segmented` and `Toolbar` have arrow keys; page strips do not |
| One semantic token struct for each appearance; components name no raw color, size or font outside it | `crates/rune-kit-core/src/tokens/kit.rs:1-3` | Same rule as D1 |
| A theme can set the size, padding and radius of a component; an empty entry keeps the built-in look | `crates/rune-kit-core/src/tokens/metrics.rs:1-4` | Titan uses recipes and `overrides`. The bar height in KIT-13 has no token |
| A component library adds its own typed tokens without a fork | `crates/rune-kit-core/src/tokens/ext.rs:1-4`, `:15-19` | Similar to extra roles in a Titan DS |
| Recipe: one function applies focus ring, state surface, elevation and inset ring to a control | `crates/rune-kit-core/src/controls/actions/skin.rs:123-150` | Titan recipes do this; a box drawn in a page must repeat each state itself |
| Slots: the leading and trailing parts are an element, or a function that receives the resolved color | `crates/rune-kit-core/src/controls/actions.rs:42-51`, `:298-323` | Titan has `slots` for DS controls; `Tag` and `ListRow` need them |

### 5.2 How it tests UI

| Practice | Citation |
|---|---|
| An accessibility audit has a closed set of rules: unnamed control, focus and role mismatch, small target, unnamed image, label not in name, duplicate sibling name, low contrast | `crates/rune/src/a11y/audit/mod.rs:27-42` |
| The contrast rule is optional and skips backgrounds that it cannot resolve | `crates/rune/src/a11y/audit/contrast.rs:1-3` |
| Component tests read the accessibility tree and act through assistive actions | `crates/rune-kit/tests/a11y/support.rs:1-2` |
| The tree is a golden file with no bounds, so a layout change does not break it. A variable accepts a reviewed change | `crates/rune-kit/tests/a11y/support.rs:166-203` |
| Overlay tests check a modal name, menu items and initial focus | `crates/rune-kit/tests/a11y/overlays.rs:34`, `:182`, `:345-356` |
| Tests wait until the runtime is idle and no timer is due, not for a fixed time | `crates/rune-kit/tests/integration/support.rs:32-43` |
| Each gallery story is a test input: no duplicate keys, and no state change on a hover sweep unless the story is on a short list | `examples/kit-gallery/src/gallery_tests.rs:101-112`, `:114-178` |
| A flow is a timed JSON script of keys, text and clicks by element key | `examples/kit-gallery/scripts/combobox.json:1-7` |

The strongest idea is that one list of stories feeds all standing checks. A new component gets every check
when it adds a story.

## 6. What our harness has and lacks

It has, from `docs/titan/testing.md` and the code:

- a harness with no window and a virtual clock, with `click`, `key`, `type_text`, `scroll`, `resize` and
  `set_scale` (`docs/titan/testing.md:23-44`);
- queries by role and name, and equivalence of frames, tab stops and the accessibility tree
  (`docs/titan/testing.md:64-69`);
- a structural audit with ten rules: layout error, duplicate id, zero area, three overflow or overlap rules
  and four hover rules (`qa_fuzz_test.zig:35-46`);
- headless scripts for whole flows. `ui/gui/testdata/headless/tab_stops.txt` is a good keyboard example.

It lacks:

| Id | Gap | Evidence | Proposal |
|---|---|---|---|
| GAP-01 | No rule for a control with no name, a small target, a duplicate name or low contrast | The ten rules in `qa_fuzz_test.zig:35-46` | Add these rules to the same audit |
| GAP-02 | No rule that a pointer target has a keyboard path | KIT-04, KIT-05; `.tab = null` list in 4.10 | Report each element with a button role that is no tab stop and has no list parent |
| GAP-03 | A script cannot assert focus, role, name or selected state | The command set in `ui/gui/headless.zig:367-580` has no such check. `tab_stops.txt` proves focus by the effect of the next key | Add `expect-focus TAG` and `expect-node TAG role name state` |
| GAP-04 | No check for a control that does nothing | KIT-01, KIT-02 | Click each enabled button in a fixture; report no state change, no request and no frame change. Also refuse a discarded result of `Button.draw` in a lint |
| GAP-05 | The audit runs in one headless script | Only `qa_audit.txt` has `audit-frame`, `audit-hover-sweep` or `audit-matrix` | Run `audit-frame` at the end of each script |
| GAP-06 | Few keyboard flows | 13 of 284 scripts have a `key` line with Tab, and some of them use it only to change tabs | One keyboard-only script for each page |
| GAP-07 | Stories do not feed the standing checks | `story.matrix` is used by the stories' own tests and `testing/perf.zig`; `docs/titan/testing.md:71-75` describes one button story | One story list for all components, used by audit, tree goldens and captures |
| GAP-08 | No golden of the accessibility tree was found | `oracle` compares two live captures, not a stored one (`docs/titan/testing.md:64-69`) | Store role, name and state for each story, with no rects |
| GAP-09 | No check for cut text with no tooltip (D9) or uneven columns (D3) across all pages | D12 asks for a separate test for each screen | Add a cut-text rule; add a column rule for lists that name their columns |

## 7. Test gaps for the later refactor

| User goal | Steps | Expected result |
|---|---|---|
| Read older commits | Git panel, Commits, "Show more" | More rows; focus stays at the control or moves to the first new row |
| Rename a session | Start a rename, move the caret, paste, press Escape | The text edits at the caret; Escape restores the title and the focus |
| Change a view by keyboard | Tab to a strip, press Right, then Tab | One stop for the strip; the selected view changes; Tab goes to the content |
| Find text | Open find in chat, diff and terminal; Enter, Shift+Enter, Escape | Same keys, count and buttons; focus returns to the old place |
| Use tool output with no mouse | Tab through a tool row | Each action has focus, a visible ring and a name |
| Understand an empty page | Open each page with no data, while it loads, and with an error | Three different states, each with a next action where one exists |
| Read usage with a screen reader | Open the usage popover | Each bar has a name and a value |

## 8. Order for the refactor

1. Fix KIT-01 to KIT-03; they do not need the new kit.
2. Add GAP-01 to GAP-04, so that each moved page gets the checks.
3. Move strips to `Tabs` and `Segmented`; add `FindBar`; extend `EmptyState`, `progress_bar` and `Tag`.
4. Design the list and row component, then move the rows in 4.10. This is the largest part.
5. Remove or adopt the unused exports in 3.1 after a compile check.

## 9. Not checked

- No capture, GUI build, unit test or headless script was run. No new script was written, so `SKIP` has no new
  entry.
- Each finding is a reading of the source. Contrast, real target size, focus return and narrow widths were not
  measured.
- The lists in section 4 come from name and pattern searches, then a reading of the main bodies. They can miss
  a copy with an unusual name. The bodies in 4.7, 4.9 and 4.10 were not all read.
- Fields, popovers and section headers were compared less fully than tabs, find bars and empty states.
- Rune was read at the cited files only. Its tests were not run.
- The five user skills were readable. The browser parts of the accessibility skill were not used.
- `zig build doc_check` passed (0 failures), but its list of documents (`tools/gate/doc_check.zig:36`) does not
  name `docs/design`, so it does not check this file. A script checked that each cited app and Titan path exists
  and has the first cited line.
