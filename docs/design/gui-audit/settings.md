# GUI audit: Settings and Usage

Date: 2026-12-22. Base commit: `014356a3e`. Scope: `ui/app/pages/settings/**`,
`ui/app/pages/usage/**` and the dialogs and forms that they open. This audit finds and proves
faults. It does not correct them.

## Method

- Client: `ymir-gui` on the fake server, `zig build headless -Dui=both -- <script names>`.
- Default window: 1400 x 1000 logical px at scale 1, theme Targino. Narrow windows: 600 x 700 and
  480 x 700.
- Evidence is the drawn text of the frame (`dump`, `dump-color`): position, size and color. The
  audit tool could write PNG captures but could not show them. Thus no person or model looked at
  a capture in this audit. See "Not checked".
- `proved`: reproduced on the fake server. `unverified`: read in the source only; the probe that
  settles it is given.
- Script names have the prefix `uxa_settings_` in `ui/gui/testdata/headless/`. Each script that
  proves an open fault fails today and has a line in `SKIP`.
- All five user skills were readable.

## Findings

| Id | Severity | Type | Status | What the user sees | Steps or script | Evidence | Source |
|---|---|---|---|---|---|---|---|
| SETTINGS-01 | broken | function | proved | A Thinking level set for a project is lost when Settings closes. No error shows. | `thinking_project` | Line 19: `=low` is not drawn after the reopen. It was drawn before the close (line 12). The General level stays (`flows`). | `settings_window.zig:1242` only draws again on `.set`; `thinking_levels.zig:325` writes the view only |
| SETTINGS-02 | broken | function | proved | Escape in a text field of the Status bar or Security page closes all of Settings. | `status_escape`, `security_escape` | Line 14 of each: `Search settings` is not drawn. | `settings_window.zig:884-899`: Escape does not examine `page_input_focused` |
| SETTINGS-03 | broken | function | proved | Escape during a profile rename, or after the first click on Delete, closes Settings. It must cancel the rename or the delete. | `rename_escape`, `delete_escape` | `rename_escape` line 15, `delete_escape` line 16: `Search settings` is not drawn. | The cancel code in `SubagentProfiles.zig:329-341` and `405-417` does not get the key; `settings_window.zig:899` closes first |
| SETTINGS-04 | broken | function | proved | A `/` typed in the status format field or in a policy rule field goes away, and the focus moves to the search field. The user cannot type a path. The next letters start a search. | `status_slash`, `security_slash` | Line 13 of each: the placeholder `Search settings` is gone, because the search field has the text. | `settings_window.zig:673-685`: the list of page fields does not have Security or Status bar; `:900-903` takes the key |
| SETTINGS-05 | broken | function | proved | The Status bar page says "click one below to insert it at the caret". A click on a field does nothing. | `status_insert` | Line 16: `Q{cost}` is not drawn after a click on `{cost}`. | `status_format_setting.zig:66` (the note), `:80-88` (plain text, no action) |
| SETTINGS-06 | wrong | function | proved | Storage: one click on Delete removes all pasted texts. No confirm and no undo. | `storage_delete` | Line 7: `=3 KB` is gone after one click. | `StoragePage.zig:342`; breaks D10 |
| SETTINGS-07 | broken | a11y | proved for the tabs | Usage: the Cost, Tokens and Limits tabs work with the mouse only. The time range uses the same code. | `usage_tab_keys` | Line 13: after Shift+Tab and Enter, `Tokens` stays `#7e706c`; a selected tab is `#c2adb0`. Space gave the same result. | `UsagePage.zig:736-737` reads `clicked`, not `fired()`; the item has no role, no name and no focus ring |
| SETTINGS-08 | wrong | function | proved | Restore defaults ignores "Start at" (General) and "Keep full-resolution images" (Chat). If one of these is the only change, the button does nothing. | `restore_start_at`, `restore_full_res` | Line 13 of each: `Restore the defaults of` is not drawn. Control: `flows` gets the confirm for "Show images in the chat". | `settings_window.zig:2032-2069`: `LocalDiffs` has no field for them; the rows are `SettingsPages.zig:271` and `:451` |
| SETTINGS-09 | wrong | a11y | proved for the tooltip | In a narrow window the page list shows icons only. Hover shows no page name. | `narrow_tooltip` (600 x 700) | Line 11: `=Keyboard` is not drawn after 1500 ms of hover on its icon. A click there opens Keyboard. | `ui/ymui/titan/shell/settings_page.zig:439`: the narrow row returns only the icon, with no tooltip and no accessible label |
| SETTINGS-10 | polish | layout | proved | At 1400 x 900 the last pages, such as About, are below the edge of the page list. | `rail_height` | Line 6: `=About` is not drawn. The row pitch is 32 px and the default dialog is 720 px high. | `settings_window.zig:963-990`, default size `:135-138` |
| SETTINGS-11 | wrong | a11y | proved | Descriptions, placeholders and unselected tabs have low contrast. | `dump-color` on General and Usage | `#7e706c` on surface `#121112`: 3.97:1; on raised `#191319`: 3.85:1 (calculated). P6 needs 4.5:1. Body ink `#a98d92` is 6.02:1. | `ui/app/components/ymir_ds.zig:148`. A1 makes Targino the default, thus a new value needs a user decision. |
| SETTINGS-12 | polish | spacing | proved | The Usage tabs are small targets. | `dump` at 1400 x 1000 | Label 18 px + 2 x `Space.xs` (2 px) = 22 px high. Expected: at least 24 px (WCAG 2.5.8); use `ControlSize.medium` (28 px). | `UsagePage.zig:726` |
| SETTINGS-13 | polish | layout | proved | Descriptions wrap to a thin column beside a wide control. | `dump` of Plugins at 1400 x 1000, General at 480 x 700 | Plugins, "Install a plugin": text 160 px wide in a column of 689 px, 3 lines or more. General, "Search with": 195 px wide of 379 px, 5 lines or more. Expected: the control goes below the text when the text column is too thin. | `settings_plugins.zig:28` (336 px field) and `:296`; `SettingsRow` |
| SETTINGS-14 | polish | consistency | unverified | Controls of the same job have many widths, all raw numbers. | Probe: measure the control rects of each page with a frame test (`Screen.rect`). | Values in the source: 56, 120, 136, 150, 160, 180, 200, 220, 240 and 336 px. Expected: a small set of named width tokens (D1). | `SettingsPages.zig:280,659`; `SubagentProfiles.zig:428,510,1128,1226`; `settings_controls.zig:15-19`; `settings_themes.zig:226`; `settings_pool.zig:33`; `settings_providers.zig:68`; `spacing_settings.zig:21` |
| SETTINGS-15 | wrong | a11y | unverified | Usage: the rows of the breakdown table open the model dialog with the mouse only. | Probe: give the fake server a usage summary with one model, focus the row, press Enter, expect the dialog. | The fake server sends no summary. | `UsagePage.zig:2161` and `:2242` read `clicked` only |
| SETTINGS-16 | wrong | function | unverified | Storage: Remove on one worktree acts at once, also when the row says "not merged". "Remove N finished" asks first. | Probe: a fake worktree list with one clean, unmerged entry; click Remove; expect a confirm. | The host keeps the branch, thus the loss is limited. | `StoragePage.zig:287-294`, compare `:223-246` |
| SETTINGS-17 | polish | a11y | unverified | A typed-value field says its value as its name, not the name of its row. | Probe: read the accessible name of a value field. | D7 asks for the name of the row. | `settings_window.zig:2232` |

### Fake-server gaps, not GUI faults

- Usage stays at "Reading usage…" and Model prices stays at "Reading the prices…", because the
  fake server does not answer these calls. The failed state has a text, and the header has a
  Refresh button.
- `settings_plugins` fails at line 7 (`=demo` is not drawn). It was in `SKIP` before this audit.
  The cause is not found: the fake server can lack the plugin list, or the page can lose it. The
  probe is a fake plugin list with one entry. This audit makes no finding from it.

### Flows that work

`uxa_settings_flows` passes. It covers: Escape closes an open select first and then Settings; the
General Thinking level stays after a reopen; a search with no result says "No settings found" and
Escape clears it; Restore defaults asks, and Escape cancels; the left arrow changes the Security
scope; the price form refuses an empty save, and Escape closes only the form.

The first audit pass ran `audit-frame` and `audit-hover-sweep` at 1400 x 900 on 15 pages, General
to Status bar. They reported no layout violation. The results for GitHub, Storage, Advanced and
About were not visible.

## Hand-drawn pieces

| Piece | Source | Titan component, or what the kit lacks |
|---|---|---|
| Usage tabs and time range | `UsagePage.zig:707-745` | `controls/segmented.zig` (Security uses a segmented control that obeys the arrow keys) |
| Usage breakdown rows, wide and narrow | `UsagePage.zig:2098-2243` | `containers/data_table.zig` or `containers/list_row.zig`; confirm that a row can have a bar in a cell |
| Share bar, its parts and legend dots | `UsagePage.zig:1131`, `1395-1455`, `2142-2240` | Kit lacks a stacked bar with parts and tooltips; `content/progress.zig` has one value. Legend dot: no component found |
| Model dialog and price form frames | `UsagePage.zig:2442`, `2597`, `2657` | `overlays/dialog.zig`; raw 740, 640, 240, 48 and 32 px need dialog size tokens |
| Usage card: bars, tick, gaps | `usage_view.zig:211-251`, `300-376` | `content/progress.zig`; the kit lacks a tick (pace) mark. Raw 2, 3, 4, 6, 10 and 12 px need `Space` tokens |
| Website link | `usage_view.zig:381-398` | `controls/text_link.zig` |
| Typed-value field | `settings_window.zig:2225-2247` | `controls/text_field.zig` in a read-only state, or a button with a field look; raw 28 px is `ControlSize.medium` |
| Search result detail | `settings_window.zig:2249-2257` | `overlays/tooltip.zig` |
| Subagent map: cards and lines | `SubagentProfiles.zig:48-54`, `851-1007` | Kit lacks a link diagram; cards can use `containers/card.zig` |
| Subagent profile pills | `SubagentProfiles.zig:304-324` | `controls/segmented.zig`, if it can wrap |
| Armed Delete ("Click again") and the worktree confirm row | `SubagentProfiles.zig:374-402`, `StoragePage.zig:223-246` | One confirm pattern on `overlays/dialog.zig`; use it for SETTINGS-06 and SETTINGS-16 |
| Status bar field list | `status_format_setting.zig:75-91` | Buttons (`controls/button.zig`) that insert the field |
| Spacing value label | `spacing_settings.zig:134` | `controls/stepper.zig`; raw 52 px |

The refactor must also give Settings one owner for keys: a focused text field takes `/` and
Escape before the page does. This corrects SETTINGS-02, 03 and 04 together. The list of field ids
in `settings_window.zig:673-685` must go away.

## Test gaps

| User goal | Steps | Expected result |
|---|---|---|
| Read the usage of a model | Fake summary with 3 models; open Usage; Tab to a row; Enter; Escape | The model dialog opens; Escape closes only the dialog; the focus is on the row again |
| Recover from a usage error | Fake error for the summary; click Refresh | The error text shows, then the data |
| Save a manual price | Fake price reply; fill the four prices; Save; delete the price | The price is in the list, then it is gone |
| Install and trust a plugin | Fake list with one plugin; trust it; turn it on; use a folder path that fails | The state shows in the row; the error names the path |
| Add a skill from a path | Type a path with `/` in "Add a skill"; Add | The path stays in the field; the skill or the error shows |
| Connect a provider | Type a wrong key; read the error; Escape; type a correct key | Escape goes back to the list, not out of Settings |
| Remove a worktree | Fake list with merged, unmerged and in-use entries | In-use has no Remove; others ask first |
| Reset a page | Change each row of a page one at a time; Restore defaults | The confirm names each changed row |

## Not checked

- No capture was looked at. Color balance, icon shape, clipped ink, focus ring look and alignment
  by eye are open. A person must look at the pages before the refactor uses them as a reference.
- Scale 2, light themes, and window sizes smaller than 480 px.
- Usage with data: charts, tables, limits, the model dialog, and the price list.
- Provider sign-in, pool forms, voice, GitHub token save and plugin install with a real result.
- Focus return to the composer after Settings closes: the probe gave no clear result.
- A screen reader. Accessible names and roles come from the source only.
- The real host, by the rules of this audit.
