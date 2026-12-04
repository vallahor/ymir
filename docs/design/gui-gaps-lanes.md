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
| `pr_detail`, `pr_error`, `pr_none`, `wave1_pr_btns` | the "+" launcher has no Pull request view | User ruling in the P956 brief. **No decision file found**: `grep (?i)pull\|\bPRs?\b docs/lessons/decisions` has one unrelated hit (`turn-fold-keeps-real-replies-visible.md:15`). Record the decision. The PR code exists (`ui/app/settings_github.zig:10`, `ui/app/pull_requests_view.zig`). |
| `openai_zai_providers` | no openai-codex provider | User decision (named in SKIP). |

## Gaps

### Status bar and context

**G1 `context_meter_unknown`: no meter after `get_session_stats`.** Bug, M.
`ui/app/status.zig:667-675` `context_share` is null until a measured token count arrives, and `Status.draw`
(`status.zig:702-842`) then draws no meter, only "$0.00". The script wants "–/500k": a meter with the window
size and an unknown count. No code reads a context window from the stats answer (`contextUsage` has no hit in
`ui/` or `server/src/`; `get_session_stats` appears only in `ui/gui/headless_agent.zig:71` and a comment in
`reconnect_test.zig:361`).

**G2 `ctx_compress`: no meter after agent-start, so no Compress button.** Bug, same root as G1, S after G1.
`status.zig:661` `context_percent` and `667-675`. The script wants "0% · 0/200k".

**G3 `context_tokens`: raw "[Context #1]" prose in the sidebar row and the window title.** Bug, S.
`ui/app/sidebar.zig:903-919` `row_title` and `ui/app/app.zig:1283-1293` `window_title` return `session_title`
as is. Only the timeline renders context chips (`ui/app/timeline_view.zig:3052-3060` `context_advance`,
`mention_file.TOK_PAD`/`TOK_END`).

### Timeline rows

**G4 `bash_progress`: the running bash row draws no `status_text` line.** Bug, M.
The wire has `ItemUpdatedData.status_text` (`ui/client/wire.zig:1646-1654`). `Timeline.update_item`
(`ui/client/timeline.zig:943-949`) returns `.ignored` unless the update has `x-ymir/lua_display` or
`x-ymir/highlight`, so the status text is dropped and the row has nothing to draw.

**G5 `select_units`: a double click on a word of the thinking row copies the whole row.** Bug, S-M.
`ui/app/timeline_selection.zig:398-524` `input`: the word unit does not apply to the thinking row.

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

**G10 `btw`: Cmd+N opens no /btw; after a prompt in the /btw tab the tab is gone.** Not confirmed (cause), M.
The key exists: `app.zig:6579-6585` (Cmd+N → `app.ask(.{ .btw = .side })`, only when `app.current() != null`),
`6587-6599` (Cmd+Shift+T → `.reopen`), `ui/app/link.zig:1261-1280` `btw_open` (`session/fork` with
`side = "btw"`). The source does not show why the script sees no tab; first check `app.current()` in the
scripted host and the tab state after `open`.

**G11 `btw_mode`: the fixture session is in Full access, the mode chip draws "Auto · sandbox ▾".** Not confirmed
(cause), S-M. `ui/app/prompt_footer.zig:117` reads the chip from `status.current`. The mode of the forked
session is not set from its parent; where the mode should come from is not located. The "· sandbox" part is by
decision (`prompt-bar-no-balanced-chip-...`).

**G12 `queue_images_sessions`: in the /btw tab, Main's queued row stays drawn.** Not confirmed (cause), S-M.
`app.zig:5386-5388` `local_queue` keys the queue by `app.current()`; the stale row means the draw or
`app.current()` still points at Main after the tab switch.

**G13 `surfaces`: Cmd+Shift+E and the launcher's Files do not open Files.** Bug, M.
`app.zig:6517-6527` (Cmd+Shift+E) calls `show_files` (`app.zig:6357-6361`), which switches `diff.surface`
but does not open or show a Files dock leaf; the launcher path `open_launcher_choice` (`app.zig:6051-6055`)
docks `.files` but the panel still draws "Views" and "Terminal". The two routes disagree on where Files lives.

### Settings and session commands

**G14 `providers`: Settings → Providers stays at "Loading…".** Bug or harness (not proven which), S-M.
`ui/app/settings_providers.zig:750-780` draws "Loading…" until its poll is answered; `link.zig:724`
`take_wanted()` → `provider_call`. First check whether the scripted host answers the provider call
(`ui/gui/headless_run.zig` `Runner.step` 1661-1792).

**G15 `settings_plugins`: Settings → Plugins lists no installed plugin.** Bug or harness (not proven which), S.
`ui/app/settings_plugins.zig`; `link.zig:2502-2545` `plugin_call`.

**G16 `storage_worktrees`: Settings → Storage stays at "Looking for worktrees…".** Bug, S-M.
`ui/app/StoragePage.zig:149` (idle → requested), `189-195` `draw_worktrees` (the string at 195);
`link.zig:723` → `sync_storage_worktrees` (`link.zig:1019-1149`) sets requested at 1041 and 1050. The answer
never moves the page out of requested.

**G17 `sandbox_switch`: "/ymir-sandbox off" goes to the agent as a plain prompt; no status.** Bug, S.
`ui/app/security_flow.zig:327` `silent_response` maps `ymir:sandbox:*` answers to "OS sandbox off for this
session" (`security_flow.zig:55`), but it has no caller outside its test (`security_flow.zig:440-474`). The
slash command is not intercepted before the prompt is sent.

### Worker cards, references and tabs

**G18 `complete_reference_chip`: Cite in Main inserts raw "@worker:yw_…".** Missing, M-L.
`ui/app/sidebar_actions.zig:191-201` `side_target_reference` inserts `"@worker:{id}"` as text (its test at 412
expects that). No code in `ui/` knows the `‹agent:…›` reference (grep: no hits), so there is no chip, copy
form or send form.

**G19 `worker_detail`, `worker_truthful_progress`: the hover card has no "Assigned step N: state" line.**
Missing, S-M. `ui/app/sidebar_card.zig:111-196` `worker_view` has `progress` (the planner summary) but no
assigned step; "Assigned step" has no hit in `ui/`.

**G20 `ymir_worker_model`: Change model… has no "provider/id" footer with Apply.** Missing, M.
`ui/app/ctx_menu.zig:522` opens the model menu with `.target_model`; `link.zig:1447` `set_worker_model` exists.
The footer and the select-then-Apply flow are absent.

**G21 `tabs_scroll`: the worker tab strip does not scroll with the wheel; a new tab past the edge stays out of
view.** Missing, M. `ui/app/diff_view.zig:1167-1226` `main_strip` and `ui/app/tabs.zig:164-184` have no wheel
or scroll handling (the `scroll_x` at `diff_view.zig:234` is not the strip). The script also needs a click to
open each tab (by decision, above).

**G22 `worker_plan_popup_close`: a click outside the planner card does not close it.** Bug, S.
`ui/app/plan_popup.zig:781-785` returns when the page is not loaded, before the outside-click dismiss at 787+;
Escape works (`769-779`).

**G23 `worker_plan_history`: the planner card pages only between the current plan and the task page.**
Missing, M. `plan_popup.zig:66` `plan_history` is read at 236, 295, 302, but app code never sets it:
`app.zig:2494-2517` `active_worker_facts` fills only `assigned_plans` (from `plan_view.zig:532`
`assigned_plans_for`); only `plan_popup_test.zig` (63, 100, 400) sets a history.

### Not confirmed

| Script | SKIP reason | Why not confirmed |
|---|---|---|
| `worker_assigned_plan` | a hover on a plan step in the planner card shows no step card | The step-card code was not located. |
| `worker_stats` | the status row draws "{model}" as raw text; no ctx in the hover card | The format site was not located. |
| `worker_plan_button` | with the Plan view open, a click on the worker row opens the hover card, not a tab | Not traced; may touch the tab-on-click decision. |

Also not confirmed: the cause of G10, G11, G12, and whether G14 and G15 are GUI or harness. The other SKIP lines
("workers fixture runs; fails at …", "needs host state", "HF WIP a51e341f, dropped") are older reference-script
gaps without a rewrite reason; they are not ranked here.

## Lanes

Each file has one owner lane. A lane that needs a line in a file it does not own sends the change to the owner
lane, or runs after it. Known handoffs are listed. Ranked by user value: what the user sees every day first.

| Rank | Lane | Gaps | Scripts (proof) | Owned files | Size |
|---|---|---|---|---|---|
| 1 | **Status bar context meter** | G1, G2, G8, G9 | `context_meter_unknown`, `ctx_compress`, `lua_display`, `native_executed` | `ui/app/status.zig`, `ui/gui/headless_agent.zig`, `ui/gui/headless_run.zig`, `tools/gate/headless_fixture.zig` | 35-45 turns |
| 2 | **Timeline rows: status, selection, links** | G4, G5, G6, G7 | `bash_progress`, `select_units`, `wrap_lines`, `microui_planner` | `ui/client/timeline.zig`, `ui/client/wire.zig`, `ui/app/timeline_view.zig`, `ui/app/timeline_selection.zig`, `ui/app/markdown.zig` | 40-55 turns |
| 3 | **/btw, queue and Files surface** | G10, G11, G12, G13, G3 (window title only) | `btw`, `btw_mode`, `queue_images_sessions`, `surfaces` | `ui/app/app.zig`, `ui/app/dock.zig`, `ui/app/prompt_footer.zig`, the queue file (`queue_file` in app.zig) | 45-60 turns |
| 4 | **Settings pages and session commands** | G14, G15, G16, G17 | `providers`, `settings_plugins`, `storage_worktrees`, `sandbox_switch` | `ui/app/link.zig`, `ui/app/settings_providers.zig`, `ui/app/settings_plugins.zig`, `ui/app/StoragePage.zig`, `ui/app/security_flow.zig` | 30-45 turns |
| 5 | **Worker references and cards** | G18, G19, G20, G3 (sidebar row) | `complete_reference_chip`, `worker_detail`, `worker_truthful_progress`, `ymir_worker_model`, `context_tokens` | `ui/app/sidebar_actions.zig`, `ui/app/sidebar_card.zig`, `ui/app/sidebar.zig`, `ui/app/ctx_menu.zig`, the model menu file, `ui/app/mention_file.zig` | 45-60 turns |
| 6 | **Worker tab strip and plan popup** | G21, G22, G23 | `tabs_scroll` (after the click fix in the script), `worker_plan_popup_close`, `worker_plan_history` | `ui/app/diff_view.zig`, `ui/app/tabs.zig`, `ui/app/worker_tabs.zig`, `ui/app/plan_popup.zig`, `ui/app/plan_view.zig`, `ui/gui/testdata/headless/tabs_scroll.txt` | 35-50 turns |

Rank reasons:

1. The context meter and the Compress button are in the status bar of every session.
2. Every turn draws tool rows, selections and links.
3. Cmd+N, Cmd+Shift+E and the queue are daily keys; Files does not open at all.
4. Providers is the first-run path; the sandbox command is a safety status the user does not see now.
5. Worker references and cards matter in worker sessions only.
6. The tab strip and the plan popup matter with many workers or plans.

Handoffs between lanes:

- Lane 3 → lane 4: `btw_open` (`link.zig:1261-1280`) and any `link.zig` change for G10 to G12. Lane 3 runs
  after lane 4 for `link.zig`, or sends the change to lane 4.
- Lane 5 → lane 3: `window_title` (`app.zig:1283-1293`) should call the chip-label function that lane 5 adds
  for `sidebar.zig` `row_title`. One call; lane 3 makes it after lane 5 merges.
- Lane 6 → lane 3: `active_worker_facts` (`app.zig:2494-2517`) needs one `.plan_history =` field from a
  `plan_view.zig` function that lane 6 adds. Lane 3 makes it after lane 6 merges.
- Lane 1: if G1 needs a status setter in `link.zig`, send it to lane 4.
- Lane 5: if G18 needs composer files (`composer*.zig`), those go to lane 5 alone; no other lane owns them.
- All lanes: `ui/gui/testdata/headless/SKIP` is the integrator's file.
