# Zig GUI gaps from the headless rewrite: ranked fix lanes

Base: main `b5194ba3`. Source: the reasons in `ui/gui/testdata/headless/SKIP` that the headless rewrite wrote,
checked against the Zig source. This is a source trace, not a runtime probe: no script was run for this document.

Proof for each gap: run its script by name with the headless checker (`zig build headless -Dgui`,
`tools/gate/headless_check.zig`; a named script runs even when SKIP lists it). Lanes do not edit `SKIP`: the
integrator removes the SKIP line of each script that passes after the merge.

Size: S = up to 10 turns, M = 10 to 25 turns, L = more than 25 turns.

Kind: **bug** (the code path exists and gives the wrong result), **missing** (no code for the feature),
**harness** (the GUI path exists; the headless host or translator does not send the event),
**by decision** (a recorded user choice; not a gap).

## By decision (not gaps)

| Script(s) | What SKIP says | Decision |
|---|---|---|
| `tabs_scroll` (part) | "the script waits for tabs that opened on their own" | `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t.md`: a worker tab opens only on a click. The script must click the rows; the wheel part stays a gap (G8). |
| `a11y_keys_commits` | no git branches view | `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t.md`: no git/jj views. |
| `dial` | does not draw "Balanced ▾" | `prompt-bar-no-balanced-chip-access-chip-shows-sandbox-only-w.md`: no Balanced chip. |
| `pr_detail`, `pr_error`, `pr_none`, `wave1_pr_btns` | the "+" launcher has no Pull request view | User ruling in the P956 brief. **No decision file found**: `grep (?i)pull\|\bPRs?\b docs/lessons/decisions` has one unrelated hit (`turn-fold-keeps-real-replies-visible.md:15`). Record the decision. The PR code exists (`ui/app/pages/settings/settings_github.zig:10`, `ui/app/pages/source_control/pull_requests_view.zig`). |
| `openai_zai_providers` | no openai-codex provider | User decision (named in SKIP). |

## Gaps

### Status bar and context

**G1 `context_meter_unknown`: no meter after `get_session_stats`.** Bug, M.
`ui/app/layouts/status/status.zig:667-675` `context_share` is null until a measured token count arrives, and `Status.draw`
(`status.zig:702-842`) then draws no meter, only "$0.00". The script wants "–/500k": a meter with the window
size and an unknown count. No code reads a context window from the stats answer (`contextUsage` has no hit in
`ui/` or `server/src/`; `get_session_stats` appears only in `ui/gui/headless_agent.zig:71` and a comment in
`reconnect_test.zig:361`).

**G2 `ctx_compress`: no meter after agent-start, so no Compress button.** Bug, same root as G1, S after G1.
`status.zig:661` `context_percent` and `667-675`. The script wants "0% · 0/200k".

**G3 `context_tokens`: raw "[Context #1]" prose in the sidebar row and the window title.** Bug, S.
`ui/app/layouts/sidebar/sidebar.zig:903-919` `row_title` and `ui/app/app.zig:1283-1293` `window_title` return `session_title`
as is. Only the timeline renders context chips (`ui/app/pages/chat/timeline/timeline_view.zig:3052-3060` `context_advance`,
`mention_file.TOK_PAD`/`TOK_END`).

**G24 `worker_stats`: the status row draws "{model}" as raw text; the worker hover card has no ctx.** Bug, S-M.
`ui/app/pages/settings/status_format_setting.zig:47` offers `{model}` ("current model") as a field, but the parser's
`Kind` enum (`ui/app/layouts/status/status_format.zig:7`) has no model field, so `{model}` stays literal text (its own test
says so: `status_format.zig:208-219`, "unsupported fields"). The hover card line ("…· 12k in / 1.1k out", no
ctx) is built in `ui/app/layouts/sidebar/sidebar_card.zig:111-196` `worker_view`; the ctx part is not traced further.

### Timeline rows

**G4 `bash_progress`: the running bash row draws no `status_text` line.** Bug, M.
The wire has `ItemUpdatedData.status_text` (`ui/client/wire.zig:1646-1654`). `Timeline.update_item`
(`ui/client/timeline.zig:943-949`) returns `.ignored` unless the update has `x-ymir/lua_display` or
`x-ymir/highlight`, so the status text is dropped and the row has nothing to draw.

**G5 `select_units`: a double click on a word of the thinking row copies the whole row.** Bug, S-M.
`ui/app/pages/chat/timeline/timeline_selection.zig:398-524` `input`: the word unit does not apply to the thinking row.

**G6 `wrap_lines`: a drag held at the right edge of a tool output does not scroll the box.** Missing, M.
`timeline_selection.zig:515-523` scrolls the lane only on the vertical edge; `ui/app/markdown.zig:790`
`edge_scroll` covers code blocks only, not tool output boxes.

**G7 `microui_planner`: a hover on a transcript link shows no link target.** Missing, S.
`timeline_view.zig:7698-7735` `LinkSite.link` handles only press and release (to `open_web`). Tool output links
show a tip (`timeline_view.zig:7966` `output_link`); markdown links do not.

**G8 `lua_display`: the Script row draws the code as one raw line.** Harness, S.
The GUI takes the server-formatted text from `item.updated` `x-ymir/lua_display` (`ui/client/timeline.zig:941-964`).
The headless agent translator (`ui/gui/headless_agent.zig` `Translator.translate` 667-818) sends no such update.
Not a GUI formatter gap: the server formats.

**G9 `native_executed`: the Script row has no "Show as executed" toggle.** Harness, S.
`timeline_view.zig:2654-2656` `add_input` shows the toggle from `row.executed` (`ui/client/timeline.zig:161`,
`299`, `476`, `723`). `headless_agent.zig` has no `executed` handling, so the row never gets it.

### /btw, queue and Files

**G10 `btw`: Cmd+N opens no /btw; after a prompt in the /btw tab the tab is gone.** Harness, M.
The GUI path exists: `app.zig:6579-6585` (Cmd+N → `app.ask(.{ .btw = .side })`), `6587-6599` (Cmd+Shift+T →
`.reopen`), `ui/app/services/link.zig:1261-1280` `btw_open` (`session/fork` with `side = "btw"`). In the headless run
the runner is the app's link (`ui/gui/headless_run.zig:6-10`), and its `perform` drops the ask:
`headless_run.zig:2212-2213` `.btw => {}`. No fork happens, so no tab opens. The lost tab after a prompt is not
traced; it follows from the same missing fork (the launcher's tab has no forked session behind it).

**G11 `btw_mode`: the fixture session is in Full access, the mode chip draws "Auto · sandbox ▾".** Harness, S.
The chip already fails at line 6, before any /btw: the scripted link sets every opened session to Auto
(`headless_run.zig:826` `take_setting(.{ .key = "mode", .value = "auto" })`), and the fixture has no mode
(`btw_mode` uses the `btw` builder, `tools/gate/headless_fixture.zig:95` and `1090-1095`). The chip reads
`status.current` (`ui/app/pages/chat/composer/prompt_footer.zig:117`). The /btw part of the script then needs G10. The
"· sandbox" part is by decision (`prompt-bar-no-balanced-chip-...`).

**G12 `queue_images_sessions`: in the /btw tab, Main's queued row stays drawn.** Not confirmed (cause), S-M.
The queue draw (`app.zig:4883` in `draw_center`) takes `local_queue` (`app.zig:5386-5388`), keyed by
`app.current()`. Main's row stays, so `app.current()` is still Main in the launcher's /btw tab. With G10 (no fork
in the scripted link) the tab may have no session of its own; confirm after G10.

**G13 `surfaces`: Cmd+Shift+E and the launcher's Files do not open Files.** Bug, M.
`app.zig:6517-6527` (Cmd+Shift+E) calls `show_files` (`app.zig:6357-6361`), which switches `diff.surface`
but does not open or show a Files dock leaf; the launcher path `open_launcher_choice` (`app.zig:6051-6055`)
docks `.files` but the panel still draws "Views" and "Terminal". The two routes disagree on where Files lives.

### Settings and session commands

G14 to G16 have one cause: in the headless run the runner replaces `link.zig`
(`ui/gui/headless_run.zig:6-10`), and the scripted link has no provider, plugin or worktree call. In
`headless_run.zig` there is no `take_wanted`, no `plugin` and no worktree listing; `Runner.step` handles only the
Storage drop and show (`headless_run.zig:1744-1755`). The GUI side waits for an answer that never comes.

**G14 `providers`: Settings → Providers stays at "Loading…".** Harness, S-M.
`ui/app/pages/settings/settings_providers.zig:750-780` draws "Loading…" until its poll is answered; in the GUI `link.zig:724`
`take_wanted()` → `provider_call` asks. The scripted link does not.

**G15 `settings_plugins`: Settings → Plugins lists no installed plugin.** Harness, S.
`ui/app/pages/settings/settings_plugins.zig`; in the GUI `link.zig:2502-2545` `plugin_call` asks. The scripted link does not.

**G16 `storage_worktrees`: Settings → Storage stays at "Looking for worktrees…".** Harness, S-M.
`ui/app/pages/settings/StoragePage.zig:149` (idle → requested), `189-195` `draw_worktrees` (the string at 195); in the GUI
`link.zig:723` → `sync_storage_worktrees` (`link.zig:1019-1149`) asks. The scripted link does not.

**G17 `sandbox_switch`: "/ymir-sandbox off" goes to the agent as a plain prompt; no status.** Bug, S.
The script wants the prompt to go to the agent (line 9) with the `ymir:sandbox:off` id, and the answer to show
the status (line 10). `ui/app/services/security_flow.zig:327` `silent_response` maps a `ymir:sandbox:*` answer to "OS
sandbox off for this session" (`security_flow.zig:55`), but it has no caller outside its test
(`security_flow.zig:440-474`): the prompt is sent with no such id, and no answer is mapped.

### Worker cards, references and tabs

**G18 `complete_reference_chip`: Cite in Main inserts raw "@worker:yw_…".** Missing, M-L.
`ui/app/layouts/sidebar/sidebar_actions.zig:191-201` `side_target_reference` inserts `"@worker:{id}"` as text (its test at 412
expects that). No code in `ui/` knows the `‹agent:…›` reference (grep: no hits), so there is no chip, copy
form or send form.

**G19 `worker_detail`, `worker_truthful_progress`: the hover card has no "Assigned step N: state" line.**
Missing, S-M. `ui/app/layouts/sidebar/sidebar_card.zig:111-196` `worker_view` has `progress` (the planner summary) but no
assigned step; "Assigned step" has no hit in `ui/`.

**G20 `ymir_worker_model`: Change model… has no "provider/id" footer with Apply.** Missing, M.
`ui/app/layouts/overlays/ctx_menu.zig:522` opens the model menu with `.target_model`; `link.zig:1447` `set_worker_model` exists.
The footer and the select-then-Apply flow are absent.

**G21 `tabs_scroll`: the worker tab strip does not scroll with the wheel; a new tab past the edge stays out of
view.** Missing, M. `ui/app/pages/diff/diff_view.zig:1167-1226` `main_strip` and `ui/app/layouts/shell/tabs.zig:164-184` have no wheel
or scroll handling (the `scroll_x` at `diff_view.zig:234` is not the strip). The script also needs a click to
open each tab (by decision, above).

**G22 `worker_plan_popup_close`: a click outside the planner card does not close it.** Bug, S.
`ui/app/layouts/overlays/plan_popup.zig:781-785` returns when the page is not loaded, before the outside-click dismiss at 787+;
Escape works (`769-779`).

**G23 `worker_plan_history`: the planner card pages only between the current plan and the task page.**
Missing, M. `plan_popup.zig:66` `plan_history` is read at 236, 295, 302, but app code never sets it:
`app.zig:2494-2517` `active_worker_facts` fills only `assigned_plans` (from `plan_view.zig:532`
`assigned_plans_for`); only `plan_popup_test.zig` (63, 100, 400) sets a history.

### Not confirmed

| Script | SKIP reason | Why not confirmed |
|---|---|---|
| `worker_assigned_plan` | a hover on a plan step in the planner card shows no step card | The step card exists: `ui/app/layouts/overlays/plan_popup.zig:322` `step_tip` → row `meta` (498) → `Tooltip` (963). Why the brief text "Preserve existing entries" is absent is not traced; the plan scripts with "HF WIP a51e341f, dropped" in SKIP say the step brief is not on the wire. |
| `worker_plan_button` | with the Plan view open, a click on the worker row opens the hover card, not a tab | Not traced; may touch the tab-on-click decision. |

Also not confirmed: the cause of G12, and the lost /btw tab after a prompt in G10. The other SKIP lines
("workers fixture runs; fails at …", "needs host state", "HF WIP a51e341f, dropped") are older reference-script
gaps without a rewrite reason; they are not ranked here.

## Lanes

Each file has one owner lane. A lane that needs a line in a file it does not own sends the change to the owner
lane, or runs after it. Known handoffs are listed. Ranked by user value: what the user sees every day first.

| Rank | Lane | Gaps | Scripts (proof) | Owned files | Size |
|---|---|---|---|---|---|
| 1 | **Status bar: context meter and format** | G1, G2, G24 (`{model}`), G8, G9 | `context_meter_unknown`, `ctx_compress`, `lua_display`, `native_executed`; `worker_stats` with lane 5 | `ui/app/layouts/status/status.zig`, `ui/app/layouts/status/status_format.zig`, `ui/gui/headless_agent.zig` | 40-55 turns |
| 2 | **Timeline rows: status, selection, links** | G4, G5, G6, G7 | `bash_progress`, `select_units`, `wrap_lines`, `microui_planner` | `ui/client/timeline.zig`, `ui/client/wire.zig`, `ui/app/pages/chat/timeline/timeline_view.zig`, `ui/app/pages/chat/timeline/timeline_selection.zig`, `ui/app/markdown.zig` | 40-55 turns |
| 3 | **Files surface, queue and window title** | G13, G12, G3 (window title only) | `surfaces`, `queue_images_sessions` (after lane 6's G10) | `ui/app/app.zig`, `ui/app/layouts/shell/dock.zig`, `ui/app/pages/chat/composer/prompt_footer.zig` | 25-40 turns |
| 4 | **Worker references and cards** | G18, G19, G20, G24 (hover card ctx), G3 (sidebar row) | `complete_reference_chip`, `worker_detail`, `worker_truthful_progress`, `ymir_worker_model`, `context_tokens`; `worker_stats` with lane 1 | `ui/app/layouts/sidebar/sidebar_actions.zig`, `ui/app/layouts/sidebar/sidebar_card.zig`, `ui/app/layouts/sidebar/sidebar.zig`, `ui/app/layouts/overlays/ctx_menu.zig`, the model menu file, `ui/app/mention_file.zig`, `composer*.zig` | 45-60 turns |
| 5 | **Worker tab strip and plan popup** | G21, G22, G23 | `tabs_scroll` (after the click fix in the script), `worker_plan_popup_close`, `worker_plan_history` | `ui/app/pages/diff/diff_view.zig`, `ui/app/layouts/shell/tabs.zig`, `ui/app/worker_tabs.zig`, `ui/app/layouts/overlays/plan_popup.zig`, `ui/app/pages/plan/plan_view.zig`, `ui/gui/testdata/headless/tabs_scroll.txt` | 35-50 turns |
| 6 | **Sandbox command and the scripted link** | G17, G10, G11, G14, G15, G16 | `sandbox_switch`, `btw`, `btw_mode`, `providers`, `settings_plugins`, `storage_worktrees` | `ui/app/services/link.zig`, `ui/app/services/security_flow.zig`, `ui/gui/headless_run.zig`, `tools/gate/headless_fixture.zig` | 45-60 turns |

Rank reasons:

1. The context meter, the Compress button and the status format are in the status bar of every session.
2. Every turn draws tool rows, selections and links.
3. Cmd+Shift+E and the launcher's Files do not open Files at all; the queue and the title show every day.
4. Worker references and cards matter in worker sessions only.
5. The tab strip and the plan popup matter with many workers or plans.
6. Most of this lane is harness: the GUI path exists and works through the real link, and the scripted link
   does not serve it (G10, G11, G14 to G16). Its one user-visible fault is G17, a safety status that the user does
   not see now; it is small, so a lane may take it first.

Handoffs between lanes:

- Lane 4 → lane 3: `window_title` (`app.zig:1283-1293`) should call the chip-label function that lane 4 adds
  for `sidebar.zig` `row_title`. One call; lane 3 makes it after lane 4 merges.
- Lane 5 → lane 3: `active_worker_facts` (`app.zig:2494-2517`) needs one `.plan_history =` field from a
  `plan_view.zig` function that lane 5 adds. Lane 3 makes it after lane 5 merges.
- Lane 3 needs lane 6's G10 before it can confirm G12; G13 does not wait.
- Lane 1: if G1 needs a status setter in `link.zig`, send it to lane 6.
- `worker_stats` passes when both lane 1 (`{model}`) and lane 4 (hover card ctx) are merged.
- All lanes: `ui/gui/testdata/headless/SKIP` is the integrator's file.
