# Reference map for the Rust/Rune GUI

This map lists each screen and state of the old GUIs, with:

- the reference captures,
- the behaviours (actions, keys, wire methods),
- the source files.

Use it to port the behaviour first and the pixels second.

- **Zig GUI** (`ui/gui/` + `ui/app/`, binary `zig-out/bin/ymir-gui`): the live reference.
- **Odin GUI** (older, in a separate repo `ymir` (Odin), commit `c25a8153d`): the reference for the Git/jj panel, hunk staging and pull requests. The Zig port of these screens has no headless script.
- **Rust GUI** (`gui/crates/ymir-gui/`): the port target.

All wire calls of the Zig GUI go through `ui/app/link.zig`. The views keep an action in the
`App` state and `link.perform` sends the request after the frame. Method names come from
`ui/client/wire.zig` (`Method`, `Params`, `Result`). Event payloads use these structs:

- `ItemDeltaData`, `ItemUpdatedData`
- `TurnCompletedData`
- `StatusUpdatedData`, `StatsUpdatedData`
- `RequestData`, `RequestResolvedData`
- `SessionUpdatedData`
- `SubagentUpdatedData`
- `SettingsUpdatedData`
- `InboxUpdatedData`

## Captures

The PNGs are not committed (`gui/.gitignore` ignores `captures/`). Paths are relative to `gui/captures/ref/`.

- `zig/<script>-sNN.png`: a `shot` line of the script itself.
- `zig/<script>-NN-<slug>.png`: an extra shot after the `wait "<slug>"` that follows a click,
  key, type or agent step (at most 8 for each script).
- `zig/<script>-end.png`: the last frame before `quit`.
- `odin/...`: the same names, from the Odin scripts.

Make them again:

- **Zig.** Insert `shot "<abs path>"` lines into a copy of `ui/gui/testdata/headless/<script>.txt`.
  Then run `zig build headless -Dui=gui -- <abs path of the copy>`. The syntax is
  `shot PATH [x y w h] [scale s]` (`ui/gui/headless.zig`).
- **Odin.** In a checkout of the Odin repo, run `./build.sh`, then
  `tools/headless_check.sh testdata/headless/<script>.txt`. Shots use relative names under
  `YMIR_HEADLESS_SHOT_ROOT`.

## Screens

### 1. Sessions sidebar and start view

- PNG:
  - `zig/fixture_sessions-*.png`
  - `zig/sidebar_menus-end.png`
  - `zig/sidebar_layout_followup-s01..s06.png`
  - `zig/sidebar-one-session.png`
  - `zig/vis3_sidebar-before-fail.png`
  - `zig/first_run-*.png`
  - `zig/start-empty.png`
  - `odin/panel_max-*.png` (layout, hide and show of the sidebar)
- Actions:
  - pick a session (subscribe to it, read its items)
  - make a new session
  - rename, fork, close, trash or untrash a session from the row menu
  - open a folder
  - show the subagent rows, the plan rows and the detail card
  - first run: add a provider
- Keys:
  - `Tab`: move the focus
  - `Enter`, `Esc`: row menu
  - `Cmd+B`: show or hide the left sidebar
  - `Shift+Esc`: restore the layout from a maximized panel
- Wire:
  - `project/sessions`, `session/create`
  - `session/subscribe`, `session/unsubscribe`
  - `session/read`, `session/items`, `session/update`, `session/fork`, `session/close`
  - `x-ymir/session/trash`, `x-ymir/session/untrash`, `x-ymir/session/reload`
  - `x-ymir/sessions/open`
  - `subagents/list`
  - `x-ymir/worktree/list`, `x-ymir/worktree/create`
  - event `SessionUpdatedData`
- Zig source:
  - `ui/app/sidebar.zig`, `sidebar_actions.zig`, `sidebar_card.zig`, `sidebar_detail.zig`, `sidebar_plan.zig`
  - `ui/app/start_view.zig`, `warm_sessions.zig`, `session_jump.zig`
  - `ui/app/link.zig` (`fetch_sessions`, `load_sessions`, `project_sessions`, `show_opened`, `finish_opening`)
  - `ui/app/frame_layout.zig`, `dock.zig`
- Odin source: `src/gui/app_sidebar*.odin`, `app_sessions.odin`, `app_project_list.odin`, `app_layout.odin`.
- Rust source: `gui/crates/ymir-gui/src/lib.rs` (scenes `empty`, `sessions`, `light`), `src/fixture.rs`, `crates/ymir-wire/src/sessions.rs`. The first run (scene `first_run`) is in `src/admin/providers.rs`.
  - Done: `src/sidebar.rs` (New session `session/create`; Open folder from a typed path, `x-ymir/sessions/open` op `get` and `project/sessions` for that root; row menu Rename `session/update`, Fork `session/fork` through the last turn of the shown session, Close `session/close` force, Move to Trash `session/close` force then `x-ymir/session/trash` force with an Undo toast `x-ymir/session/untrash`; Close and Trash of the selected session unsubscribe it and clear the selection; Sessions and Trash filters with Restore `x-ymir/session/untrash`; subagent rows under their session from `subagents/list` and `subagent.updated`, detail card with Pause, Resume, Cancel, Discard; worktrees list, create, remove, merge `x-ymir/worktree/*`, no Merge for a detached worktree; one confirm dialog (`roster::Confirm`) before Close, Trash, worktree Remove and Merge, subagent Cancel and Discard), `src/keys.rs` (`Cmd/Ctrl+B`), `src/scenes.rs` (scenes `session_menu`, `subagents`, `worktrees`), `crates/ymir-wire/src/roster.rs`, tests `tests/sessions_timeline.rs`.
  - Not done: plan rows (the wire has no plan list for the sidebar), `x-ymir/session/reload`, a native folder dialog, `Enter`/`Esc` keyboard navigation of the row menu beyond what `Menu` gives, `Shift+Esc` layout restore, the Zig look. The Trash list holds only the sessions trashed while the GUI runs: `project/sessions` takes only `project`, `root`, `limit` and `before`, and the wire lists no trashed sessions.

### 2. Timeline and streaming

- PNG:
  - `zig/gui_turn-*.png`
  - `zig/vis3_turn-*.png`
  - `zig/working-*.png`
  - `zig/thinking-end.png`
  - `zig/tool_running-*.png`
  - `zig/bash_progress-*.png`
  - `zig/codemode_calls-*.png`
  - `zig/tool_groups-end.png`
  - `zig/lua_display-*.png`
  - `zig/jump_bottom-*.png`
  - `zig/timeline_find-*.png`
  - `zig/script_card_bash-*.png`
  - `zig/edit_counts-*.png`
- Actions:
  - stream the agent text (deltas)
  - show the "working" and "thinking" rows
  - show a tool row with its live tail, bash progress and code mode calls
  - fold and unfold tool groups
  - jump to the bottom, and follow while new text arrives
  - find in the timeline
  - show the edit counts
- Keys:
  - `Enter`: send
  - `Cmd+F`: open the timeline find
  - `Enter`, `Shift+Enter`: go to the next or previous match
  - `Esc`: close the find
- Wire:
  - `turn/start`, `turn/interrupt`
  - `session/items`, `session/stats`
  - events `ItemDeltaData`, `ItemUpdatedData` (`x-ymir/lua_display`, progress), `TurnCompletedData`, `StatusUpdatedData`, `StatsUpdatedData`
  - item payloads `ToolCallData`, `AgentMessageData`, `CommandData`, `NoticeData`, `CompactionData`
- Zig source:
  - `ui/app/timeline_view.zig`, `timeline_layout.zig`, `timeline_rail.zig`, `timeline_selection.zig`
  - `ui/app/timeline_find.zig`, `timeline_find_index.zig`
  - `ui/app/turn_card.zig`, `turn_fold.zig`, `turn_fold_replies.zig`, `tool_row.zig`
  - `ui/app/rich_block.zig`, `rich_block_view.zig`, `status.zig`
- Odin source: `src/gui/app_center.odin`, `app_turn_card.odin`, `app_turn_md.odin`, `app_tools.odin`, `app_tool_groups.odin`, `app_working.odin`, `app_find.odin`, `app_rail.odin`.
- Rust source: `src/lib.rs` (scenes `timeline`, `streaming`), `src/cards/tool_call.rs`, `src/cards/reasoning.rs`, `crates/ymir-wire/src/timeline.rs`.
  - Done: `src/timeline_find.rs` (`Cmd/Ctrl+F` find bar, match count, Next and Previous, `Enter`/`Shift+Enter`, `Esc`, rows with a match filled, the current one stronger; Jump to bottom while scrolled up), `crates/ymir-wire/src/find.rs`, scene `timeline_find`.
  - Not done: highlight of the match ranges inside the text (rows are marked whole), find in tool output, the Zig look.

### 3. Ask, approval, dialog and plan cards

- PNG:
  - `zig/ask-*.png`
  - `zig/ask_rich-*.png`
  - `zig/dialogs-*.png`
  - `zig/plan_tool_summary-*.png`
  - `zig/plan_none-*.png`
  - `zig/human_agent_cards-s01.png`
- Actions:
  - pick an answer, or type a free answer
  - answer a question with several steps (`1/3`, `2/3`)
  - confirm, pick or cancel in a dialog
  - approve or refuse a tool
  - see the plan summary and the plan popup
- Keys:
  - `Up`, `Down`: move between the options
  - `Tab`: go to the free text
  - `Enter`: answer
  - `Esc`: dismiss
- Wire:
  - `request/respond`
  - events `RequestData`, `RequestResolvedData`
  - `plan/read`
  - item payload `DialogResult`
- Zig source:
  - `ui/app/ask.zig`, `ask_card.zig`, `ask_refs.zig`
  - `ui/app/card.zig`, `card_associations.zig`, `dialogs.zig`, `security_flow.zig`
  - `ui/app/plan_view.zig`, `plan_popup.zig`
- Odin source: `src/gui/app_ask.odin`, `app_ask_refs.odin`, `app_dialogs.odin`, `app_plan.odin`, `app_plan_popup.odin`, `app_plan_progress.odin`, `app_security.odin`.
- Rust source: `src/cards/ask.rs`, `approval.rs`, `plan.rs`, `scenes.rs`, `mod.rs`.

### 4. Composer, queue and mentions

- PNG:
  - `zig/gui_compose-*.png`
  - `zig/queue_timeline-*.png`
  - `zig/queue_scroll-*.png`
  - `zig/mention_chips-*.png`
  - `zig/mention_kinds-*.png`
  - `zig/mention_paths-*.png`
  - `zig/slash_menu-end.png`
  - `zig/model_picker_parity-*.png`
  - `zig/thinking_picker-*.png`
- Actions:
  - edit text (selection, caret)
  - send a prompt
  - queue a prompt while a turn runs, or steer it into the turn
  - edit, cancel or show all of the queued entries
  - `@` mentions of files, symbols and kinds, shown as chips
  - `/` slash commands
  - pick the model and the thinking level
- Keys:
  - `Enter`: send, or queue while a turn runs
  - `Cmd+Shift+Enter`: steer
  - `Alt+Up`: edit the last queued entry
  - `Cmd+A`, `Backspace`, `Shift+Home`, `Left`: edit the text
  - `Esc`: close a popup
- Wire:
  - `turn/start`, `turn/interrupt`
  - `queue/list`, `queue/cancel`, `queue/clear`
  - `x-ymir/files/find`, `x-ymir/symbols/find`, `x-ymir/fs/exists`
  - `commands/list`, `model/list`, `settings/write` (model and thinking at the session scope)
  - `skills/set`
- Zig source:
  - `ui/app/composer.zig`, `prompt_footer.zig`, `drafts.zig`, `recall.zig`
  - `ui/app/queue.zig`, `queue_link.zig`
  - `ui/app/mention.zig`, `mention_chips.zig`
  - `ui/app/slash_menu.zig`, `skills_menu.zig`, `thinking_levels.zig`, `model_tools.zig`
- Odin source: `src/gui/app_input.odin`, `app_queue.odin`, `app_mention*.odin`, `prompt_mentions.odin`, `app_thinking*.odin`, `app_attach.odin`.
- Rust source:
  - `src/composer/composer.rs`, `queue_view.rs`, `mention_popup.rs`, `attachments.rs`, `mod.rs`
  - `src/lib.rs` (scenes `composer`, `queue`, `mentions`)
  - `crates/ymir-wire/src/queue.rs`, `crates/ymir-wire/src/mention.rs`

### 5. Command palette

- PNG:
  - `zig/palette-open.png`
  - `zig/a11y_keys_palette-*.png`
  - `zig/a11y_keys_header-*.png`
  - `zig/settings_pages-01-actions.png`
  - `odin/palette_actions-*.png`
- Actions:
  - filter the commands and skills (fuzzy match, with the matched characters in the accent color)
  - open the settings levels and their values in place
  - preview a theme
  - run "New session in", toggle the left sidebar, search
- Keys:
  - `Cmd+K`: open the palette
  - typing: filter
  - `Up`, `Down`: move (the cursor wraps at the ends)
  - `Enter`: run the row, or open its level
  - `Esc`: go back one level, or close
  - `Cmd+,`: open the settings
  - `Cmd+B`: show or hide the left sidebar
- Wire:
  - `commands/list`
  - `settings/schema`, `settings/read`, `settings/write`
  - `model/list`
- Zig source: `ui/app/palette.zig`, `settings_index.zig`, `crumb_menu.zig`, `field_menu.zig`.
- Odin source: `src/gui/app_palette.odin`.
- Rust source: none yet.

### 6. Quick switcher

- PNG:
  - `zig/quick_switcher-open.png`
  - `zig/quick_switcher-filtered.png` (typed `set`)
- Actions:
  - one fuzzy list over:
    - open and recent sessions of all projects
    - projects and `+ Open folder…`
    - Git worktrees
    - workspace files
    - palette commands
  - category tabs and prefixes
- Keys:
  - `Cmd+P` (`Ctrl+P` on other platforms): open the switcher
  - typing: filter
  - `Up`, `Down`, `Enter`: pick a row
  - `Esc`: close
- Wire:
  - `project/sessions`
  - `x-ymir/files/find`
  - `x-ymir/worktree/list`
  - `session/subscribe` (when you pick a session)
- Zig source: `ui/app/quick_switcher.zig` (it uses `palette.zig`, `sidebar.zig`, `start_view.zig`).
- Odin source: none.
- Rust source: none yet.

### 7. Files view and file tree

- PNG:
  - `zig/files_view-*.png`
  - `zig/files_tree-*.png`
  - `zig/files_inset-*.png`
  - `odin/files_view-*.png`
  - `odin/files_tree-*.png`
  - `odin/files_chip-*.png`
  - `odin/wave1_files_btns-*.png`
- Actions:
  - open the tree and expand or collapse folders
  - filter the tree
  - open a file: text, markdown preview, image, binary notice
  - select lines, find in the file
  - add a line comment to the prompt
  - copy
- Keys:
  - `Cmd+Shift+E`: open the file tree
  - `Left`, `Right`: collapse, expand
  - `Down`, `Enter`: move, open
  - `Cmd+F`: find in the file
  - `Cmd+C`: copy
  - `Cmd+Enter`: add the comment to the prompt
  - `Esc`: close
- Wire: `x-ymir/files/find`, `fs/read`, `x-ymir/fs/exists`.
- Zig source:
  - `ui/app/files_view.zig`, `FileTree.zig`, `PathCache.zig`
  - `ui/app/MarkdownPreview.zig`, `ImagePreview.zig`
  - `ui/gui/file_reveal.zig`
- Odin source: `src/gui/app_files.odin`, `app_markdown.odin`, `app_images.odin`.
- Rust source: none yet.

### 8. Diff view

- PNG:
  - `zig/diff_fold-*.png`
  - `zig/diff_hbar-*.png`
  - `zig/diff_toolbar_resize-end.png`
  - `zig/themes_diff-*.png`
  - `odin/diff_files-*.png`
  - `odin/diff_select-*.png`
  - `odin/diff_copy-*.png`
  - `odin/diff_find-*.png`
  - `odin/diff_toolbar-*.png`
  - `odin/diff_readonly-*.png`
  - `odin/diff_show_file-*.png`
  - `odin/diff_source-*.png`
  - `odin/diff_hscroll-*.png`
  - `odin/a11y_keys_diff-*.png`
  - `odin/themes_diff-*.png`
- Actions:
  - pick the source: Git changes, all recorded edits, last run, or one turn
  - list the files, fold and unfold hunks, scroll sideways
  - select lines and add a comment to the prompt
  - copy
  - find in the diff
  - show the whole file
  - refresh
  - undo the recorded edits
- Keys:
  - `Up`, `Down`, `Home`, `End`, `Left`, `Right`, `Enter`: move in the source list and the file list
  - `Cmd+F`: find
  - `Enter`, `Shift+Enter`: go to the next or previous match
  - `Cmd+Enter`: send the comment
  - `Esc`: close
- Wire:
  - `vcs/diff` (async, with `against`, `subagent`, `stats_only`)
  - `vcs/status`
  - `files/history`, `files/undo`
  - `fs/read`
- Zig source:
  - `ui/app/diff_view.zig`, `diff_body.zig`, `diff_patch.zig`, `diff_selection.zig`, `diff_find.zig`
  - `ui/app/DiffPending.zig`, `SubagentDiff.zig`
  - `ui/app/link.zig` (the `vcs/diff` dispatch near line 1997, `install_diff`)
- Odin source: `src/gui/app_diff.odin`, `app_diff_sel.odin`, `app_diff_text.odin`, `app_diff_find.odin`, `app_diff_ts.odin`, `app_hscroll.odin`.
- Rust source: none yet.

### 9. Git and jj panel, hunk staging (Odin reference)

- PNG:
  - `odin/git_panel-*.png`
  - `odin/git_panel_files-*.png` (stage a hunk, stage the selected lines)
  - `odin/git_panel_tabs-*.png`
  - `odin/git_panel_keys-*.png`
  - `odin/git_panel_confirm-*.png`
  - `odin/git_panel_rename-*.png`
  - `odin/git_panel_open-*.png` (stage and unstage a hunk)
  - `odin/git_branches-*.png`
  - `odin/git_commits-*.png`
  - `odin/git_w1_stage-*.png`
  - `odin/git_w1_commit-*.png`
  - `odin/git_merge_banner-*.png`
  - `odin/git_stash_renumber-*.png`
  - `odin/git_cherry_conflict-*.png`
  - `odin/wave1_stage_btns-*.png`
  - `odin/jj_flow-*.png`
  - `odin/jj_panel_tabs-*.png`
  - `odin/jj_conflict-*.png`
  - `odin/jj_rewrite-*.png`
  - `odin/jj_diff_readonly-*.png`
  - `odin/jj_no_git-*.png`
  - `odin/a11y_keys_commits-*.png`
- Actions:
  - toolbar: branch, ahead/behind, Fetch, Pull, Push
  - banner for a paused operation or a conflict (merge, cherry-pick)
  - five tabs:

    | Git      | jj          |
    | -------- | ----------- |
    | Status   | Status      |
    | Changes  | Working copy |
    | Branches | Bookmarks   |
    | Commits  | Log         |
    | Stash    | Operations  |

  - stage, unstage or discard a file, a hunk or the selected lines
  - commit composer: message, Amend, Commit, Push, Undo
  - confirmation strip
  - checkout, revert and cherry-pick from the log
  - stash and drop
  - jj: commit into a change, split a hunk, bookmarks, undo the last operation
  - "Ask the agent" presets
  - worktrees: open, remove, merge
- Keys:
  - `1`-`5`: tabs
  - `j`, `k`, `Up`, `Down`: move
  - `Space`: stage or unstage
  - `Enter`: open
  - `d`: discard
  - `s`: stash
  - `c`: commit
  - `y`: copy
  - `Cmd+Enter`: commit
  - `Cmd+Z`: undo
  - `Esc`: cancel
- Wire:
  - Odin runs `git` and `jj` in the app: a worker thread in `src/git` sends the results back as an SDL event (`src/gui/app_git.odin`). It uses no wire method.
  - Zig (`ui/app/git_panel.zig`) keeps the action in `App.pending_git_action`. `link.zig` (`sync_worktrees`) sends only the worktree actions: `x-ymir/worktree/list`, `x-ymir/worktree/remove`, `x-ymir/worktree/merge`, and an open of the folder. "Ask the agent" sends `turn/start` through the queue.
  - The wire has no method for stage, unstage, commit, push or stash. Before you port these actions, decide where they run: a new wire method, or a local worker as in Odin.
- Zig source: `ui/app/git_panel.zig`, `jj_panel.zig`, `app.zig` (`dispatch_git_action`, `take_git_action`), `link.zig` (`sync_worktrees`). There is no Zig headless script for this panel.
- Odin source:
  - `src/gui/app_git.odin`, `app_git_panel.odin`, `app_git_tabs.odin`
  - `src/gui/app_branches.odin`, `app_commits.odin`, `app_stage.odin`, `app_jj.odin`, `app_panel_keep.odin`
  - `src/git/` (the worker, and the `jj` code)
- Rust source: `crates/ymir-gui/src/git/` (`mod.rs` state, worker and keys, `view.rs`, `scenes.rs`: scenes `git`, `git_hunks`, `jj`, `git_log`, `git_stash`, `git_branches`), `crates/ymir-gui/src/confirm.rs` (the confirm dialog) and `crates/ymir-wire/src/vcs.rs` (commands, the `Runner` trait, parsers of `git status --porcelain=v2`, `git diff` hunks, `git log`, `git branch`, `git stash list`, `jj status` and `jj log`). Tests: `crates/ymir-gui/tests/git_panel.rs`. The panel runs `git` and `jj` as child processes on a worker thread, as Odin does. Done: the staged, unstaged and untracked lists, the diff of a file, stage and unstage of a file or a hunk, commit, jj status, log, describe and new change, the branch and the bookmarks; the Git tabs Changes, Log, Branches and Stash; Fetch, Pull and Push (`jj git fetch` and `jj git push` for jj) with progress and a result banner; discard of a file or a hunk after a confirm; stash push, pop and drop (pop and drop after a confirm); the log actions checkout, copy hash and revert (after a confirm); branch switch and create; the keys `1`-`4`, `j`, `k`, `Up`, `Down`, `Enter`, `d`, `s`, `c`, `y`, `Cmd+Enter` and `Esc`. Not done: the Status and Worktrees tabs, the jj Bookmarks and Operations tabs, jj discard, line staging, cherry-pick and reset from the log, stash apply and its options, the paused operation and conflict banners, Amend, Undo, "Ask the agent" and the worktrees.

### 10. Pull requests (Odin reference)

- PNG: `odin/pr_list-*.png`, `odin/pr_detail-*.png`.
- Actions:
  - ask for a token, then show the signed-in user
  - list the pull requests and open one
  - see the files of a pull request and its diff
- Keys: `Esc`: close.
- Wire: none. The GitHub API is called from the client (`YMIR_GITHUB_FAKE` for tests).
- Zig source: `ui/app/PullRequests.zig`, `pull_requests_view.zig`, `GitHubSource.zig`, `github.zig`, `issue_pr_search.zig`, `ui/gui/github_loader.zig`.
- Odin source: `src/gui/app_pr.odin`.
- Rust source: none. The host has no wire method for the pull requests; a port must call the GitHub API from the client.

### 11. Settings window

- PNG:
  - `zig/settings_pages-*.png`
  - `zig/settings_models-*.png`
  - `zig/search_settings-*.png`
  - `zig/settings_keys-01-search_with.png`
  - `zig/themes_diff-01-interface_theme.png`
  - `odin/settings_pages-*.png`
- Actions:
  - pages for models, providers (key, sign-in, custom, pool), themes, keys, plugins, grammars and the search tool
  - search the settings
  - each value has a scope: global, project or session
- Keys:
  - `Cmd+,`: open the settings
  - `Cmd+K`: palette route to the settings
  - `Enter`: pick
  - `Esc`: close
- Wire:
  - `settings/schema`, `settings/read`, `settings/write`
  - `model/list`
  - `x-ymir/providers/list`, `x-ymir/providers/key`, `x-ymir/providers/signin`, `x-ymir/providers/custom`, `x-ymir/providers/models`, `x-ymir/providers/pool`
  - `x-ymir/plugin/inspect`, `x-ymir/plugin/set`
  - `x-ymir/grammars/status`, `x-ymir/grammars/install`
  - event `SettingsUpdatedData`
- Zig source:
  - `ui/app/settings_window.zig`, `SettingsPages.zig`
  - `ui/app/settings_providers.zig`, `settings_pool.zig`, `settings_themes.zig`, `settings_keyboard.zig`, `settings_plugins.zig`, `settings_fff.zig`, `settings_about.zig`, `settings_controls.zig`
  - `ui/app/WindowThemes.zig`, `theme_presets.zig`, `FontSettings.zig`
- Odin source: `src/gui/app_settings*.odin`, `app_providers.odin`, `app_themes.odin`.
- Rust source: `src/theme.rs` (themes), `src/pages.rs` (sections), `src/admin/` (`providers.rs`, `grammars.rs`, `search.rs`, scenes `providers`, `first_run`, `plugins`, `grammars`), `crates/ymir-wire/src/admin.rs` and `client/admin_calls.rs`. Done: the providers list with a masked key field (`x-ymir/providers/key`; the key is never kept or shown), sign-in, custom providers (add, remove), a provider's models, the credential pool list; the first run "Set up a provider" in the start view when no provider is set; the plugin enable and trust; the grammars status, install of the missing ones and the progress and installed events; the settings search over the `settings/schema` labels, with the value of each layer (global, project, session) and a write per layer (a switch for booleans, Clear for the others). Not done: the pool add/remove/reset actions, the custom provider edit, a free-text editor of a searched value, the fff search tool page and the about page.

### 12. Usage page

- PNG:
  - `zig/usage-end.png`
  - `zig/usage_providers-end.png`
  - `zig/audit_usage_pace-*.png`
  - `odin/usage-*.png`
- Actions:
  - totals and cost for a window (24h, 7d, 30d, 90d, all)
  - group by model, day, hour, project, session or provider
  - provider limits and pace
  - price overrides, and a refresh of the prices
- Keys: `Esc`: close.
- Wire:
  - `x-ymir/usage.summary`, `x-ymir/usage.price_override`, `x-ymir/usage.price_refresh`
  - `x-ymir/usage`
- Zig source: `ui/app/UsagePage.zig`, `usage_view.zig`, `model_prices.zig`, `spend_watch.zig`.
- Odin source: `src/gui/app_usage.odin`, `app_model_prices.odin`, `app_spend.odin`.
- Rust source: the usage page in `src/pages.rs` and `src/admin/usage.rs`, `crates/ymir-wire/src/usage.rs` and `admin.rs` (prices and limits). Done: windows, group by, charts and table; the provider limit windows with their pace (`x-ymir/usage`); the manual prices (list, set with rate checks, delete) and the price refresh. Not done: the spend watch and the price table of all models.

### 13. Sandbox and security view

- PNG: `zig/sandbox_switch-01-os_sandbox_off_for_this_sess.png`, `zig/sandbox_switch-02-usage_ymir_sandbox_on_off.png`.
- Actions:
  - a Policy (agent rules) toggle and an OS sandbox (shell isolation) toggle, both off by default
  - each toggle has a global, project and session layer
  - revoke secret grants
  - the `/ymir-sandbox on|off` command
- Keys:
  - `Cmd+A`, `Backspace`: clear the composer text
  - `Enter`: send `/ymir-sandbox`
  - `Esc`: close
- Wire: `settings/write`, `settings/read`, `session/policy_log`.
- Zig source: `ui/app/SandboxView.zig`, `security_flow.zig`.
- Odin source: `src/gui/app_sandbox.odin`, `app_security.odin`, `app_trust.odin`.
- Rust source: `crates/ymir-gui/src/admin/sandbox.rs` (scene `sandbox`), `crates/ymir-wire/src/admin.rs` (`Scope`, `layer_value`, `grants`, `revoked`, `PolicyLogRow`). Done: the Policy and OS sandbox choice (Inherit, Off, On) of each layer (global, project, session), a notice of each acknowledged security write, the revoke of secret and policy grants (project and session only), the policy log with a note when the host lacks `session/policy_log`. The level and network selects write the project layer. Not done: the policy default, the rule lists, `net_allow`, the effective banner and the `/ymir-sandbox` command.

## Gaps in the captures

- These Zig scripts fail on the current base, also without changes. Their captures stop where
  the script fails:

  | Script | Failure |
  | ------ | ------- |
  | `gui_sidebar` | `:3` `not drawn: "=Sessions"`. No PNG; use `sidebar-one-session.png`. |
  | `vis3_sidebar` | `:5` `"alpha one"`. Only `vis3_sidebar-before-fail.png`. |
  | `vis3_new` | `:6` `"alpha one"`. No PNG. |
  | `human_agent_cards` | `:24` `"Task: Tally the rest"`. Only `-s01`. |
  | `settings_keys` | `:15` `"<Rotate_Ccw>"`. Only `-01`. |
  | `sandbox_switch` | `:18` `"=OS sandbox for bash"`. Only `-01`, `-02`. |

- The Zig GUI has no headless script for the Git/jj panel or the pull requests. Use the Odin captures.
- The Odin repo has no `gui_sidebar` or `gui_turn` script.
- For the Rust settings keys and sandbox layers (sections 11 and 13), `settings_keys` and `sandbox_switch` give only their first shots: compare the Rust scenes `sandbox` and `providers` with the Odin captures.
