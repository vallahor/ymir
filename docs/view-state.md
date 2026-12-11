# Session and worker view state

Inventory at `int/1203-w8`. The identity is the session id on Main and the run id on a worker
tab. The worker roster index, preview tab position and project root are not view identities.

| Choice | Live owner | What happens on a switch |
| --- | --- | --- |
| Chat expansion | `timeline_view.View`: `open`, `groups_open`, `turn_folds_open`, script section and wrap bits, `diff_full`, user, notice and card folds | `App.reset_panels` resets the main view. `link.leave_worker` and `load_worker` reset the shared worker view. `WorkerViewCache.expanded` is not the renderer's fold state. |
| Chat position and selection | `View.cursor`, `away`, `shift`, selection, `last_first` and the scroll list in the UI context; nested code and tool scroll maps | `View.reset` clears selection, follow and nested scroll state. `forget` discards the list id and pixel index. |
| Diff files and position | `DiffView.files[].open`, `picked_file`, `body.first` and `body.selection` | `save_keep` snapshots these by index. `switch_diff_view` defers `put_keep` until files arrive. Session restore calls `load_keep` before the files arrive. |
| Right tab | `DiffView.surface` plus file/terminal display choice | `SessionPanelKeep.surface` is used on session switches but not worker switches. |
| File tab | `FileTree.open_path()` and `DiffView.file_shown` | One open file, not a list. `FileKeep` reopens it by path. Leaving the root while a worker shows writes the worker's file into the root keep. |
| Terminal | `App.terminals.selected` | One app-wide selection. The id identifies a live terminal slot; a new process does not own that terminal. |
| Find | `View.find` and `DiffView.find`, each with inline query bytes and a derived hit index | Chat reset clears the query. No per-view find query is captured in the diff keep. |

`App.session_panel_keeps` holds up to 64 entries in memory. GUI persistence goes through
`state_bridge.capture` / `restore`, the bounded state codec and `state_store.Store`.
The baseline does not serialize these view keeps. Transcript contents, rendered lines,
search hits and terminal processes are not preferences.
