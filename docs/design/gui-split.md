# GUI repository split (`../ymir-gui`)

Design for moving the desktop GUI out of `ymir` into its own repository at `../ymir-gui`
(binary `ymir-gui`), so `ymir` build, check, test, and gate steps never compile GUI code.

- **Authority:** User decision 2026-12-10, lesson 369 (desktop client is `ymir-gui` in
  `../ymir-gui`; `ymir` keeps `ymir-server`, the TUI/CLI binary `ymir` per lesson 368, and
  what the TUI needs).
- **Contract:** The wire protocol (`docs/api/schema-v1.json`) is the sole runtime boundary
  between `ymir-server` and all clients.
- **Scope:** Design only; no code changes in this document.

---

## 1. Inventory

Every path under `ui/`, `shared/`, GUI-coupled `server/` files, GUI `tools/`, `licenses/`,
docs, and skills, verified from the current tree (`2484fb534`).

File counts list total tracked files and `.zig` breakdown (`src` = non-`*_test.zig`,
`test` = `*_test.zig`).

| Path | Files | Used by | Disposition | Notes |
| --- | --- | --- | --- | --- |
| `ui/gui/` | 413 (59 src, 20 test, 318 `testdata/` incl. 297 headless, 5 `icons/`, 2 `fonts/`, 2 `sherpa/`, 7 C/ObjC/Metal/headers) | GUI; `ui/tui/oneshot.zig:310` calls `state_store.start_at`; `server/tests/gui_state.zig` tests `state_store` | **Goes** to `../ymir-gui` | Extract 40-line `start_at` preference reader into `ui/tui/` using `state_db` + `state_paths` first. |
| `ui/app/` | 249 (129 src, 63 test, 57 `testdata/`) | GUI; `ui/tui/` imports 3 pure-data slices (`ProviderUsage`, `status` state/constants, `subagent_activity` workflow line) | **Goes** to `../ymir-gui` | Move `ProviderUsage.zig` and the pure data types of `status` and `subagent_activity` into `ui/client/` so both TUI and GUI import them with zero copy. |
| `ui/ymui/` (incl. `kit/` 57 `.zig`, `themes/` 16 `.zig`, `clay.c`, 14 `testdata/`) | 258 (164 src, 79 test, 1 `clay.c`, 14 `testdata/`) | GUI (`ui/app`, `ui/gui`); TUI imports `ymui.event`, `ymui.markdown`, plus unused-by-live-TUI `paint`/`renderer`/`gallery` | **Goes** to `../ymir-gui` | Keep pure-`std` `markdown.zig` in `ui/client/markdown.zig`; own a lean `ui/tui/event.zig` in `ui/tui/`; delete TUI Clay prototype (`paint.zig`, `paint_test.zig`, `--gallery`, `--bench`). |
| `ui/client/` | 14 (12 src, 2 test) | TUI, GUI, `tools/gate/restart.zig` | **Stays** in `ymir` | Public Zig module `ymir_client` exported by `ymir/build.zig` (`build.zig:960`). |
| `ui/tui/` | 22 (13 src, 6 test, 3 `testdata/app_*.txt`, 1 `tests/restore_fixture.zig`) | TUI; `server/src/main.zig:83,210` imports `ui/tui/oneshot.zig` | **Stays** in `ymir` (trimmed) | Delete `paint.zig`, `paint_test.zig`, and 3 unreferenced `testdata/app_*.txt` files; slim `renderer.zig` to terminal loop + probe. |
| `ui/print_main.zig` | 1 | Print-only `bin/ymir` when `!gui_enabled` (`build.zig:1143-1154`) | **Stays** then retires | Retires when `ui/tui/main.zig` becomes `bin/ymir` (lesson 368). |
| `shared/Version.zig` | 1 | Server (`ymir_version`), `tools/release/main.zig` | **Stays** in `ymir` | Export as module `ymir_version` for `../ymir-gui` release/versioning. |
| `shared/pty.zig` | 1 | Server, GUI (`TerminalRuntime.zig`), `tools/gate/smoke.zig` | **Stays** in `ymir` | Export as module `pty` (pulls `ghostty-vt`). |
| `shared/safe_root.zig` | 1 | Server (26 refs), `ui/client` tests (2), tools (7) | **Stays** in `ymir` | Export as module `safe_root` (for `../ymir-gui` `headless_check` / `gui_idle`). |
| `shared/state_paths.zig` + `shared/windows_folders.zig` | 2 | Server, `safe_root`, GUI (`persistence.zig`), tools | **Stays** in `ymir` | Export `state_paths` as a module. |
| `shared/sqlite.zig` | 1 | Server, `shared/store.zig`, `tools/{hostlink_probe,branch_ledger}` | **Stays** in `ymir` | Export as module `sqlite` (or transitively via `state_db`). |
| `shared/store.zig` + `shared/schema.zig` | 2 | Server, GUI (`state_store.zig`, `live_subagents_test.zig`), `headless_check.zig` | **Stays** in `ymir` | Export `state_db` as a module so `ymir.db` and `project.db` schemas never drift. |
| `shared/io_threaded.zig` (+ `tools/threaded_patch.zig`) | 2 | GUI only (`build.zig:1407-1412, 1703-1731`) | **Goes** to `../ymir-gui` | Windows thread-parking patch used only by `ui/gui/main.zig`. |
| `shared/native_subscription.zig` | 1 | `ui/app/pages/settings/settings_providers.zig` only (wired into `ymir_server` at `build.zig:125`, zero imports in `server/src/`) | **Goes** to `../ymir-gui` | 6-line provider page constant; remove unused `addImport` from `ymir_server`. |
| `server/tests/gui_state.zig` | 1 | Cross-boundary `ymir.db` state test (`ymir_server` + `state_store` + `ymir_app`) | **Goes** to `../ymir-gui` | Only file under `server/` that imports GUI code (`build.zig:1046-1058`). |
| `server/src/host/gui_ops.zig` | 1 | Server wire RPC handlers (`x-ymir/session/trash`, `open_sessions`, `quit`, `worktree`) | **Stays** in `ymir` | Imports zero `ui/*` files; pure wire implementation. |
| `server/src/main.zig` | 1 | Server binary; imports `oneshot` (`ui/tui/oneshot.zig`) at lines 83, 210-211 | **Stays** in `ymir` | Zero GUI dependency once `oneshot.zig` stops importing `ui/gui/state_store.zig`. |
| `server/src/search/confine.zig` | 1 | Server search; imported by `ui/gui/file_reveal.zig:3` as `project_paths` (`build.zig:1397-1402`) | **Stays** in `ymir` | Break boundary violation: replace `file_reveal.zig`'s single `confine.kind_of` call with a ~25-line local regular-file check in `../ymir-gui`. |
| `server/src/agent/stb_png.{h,c}` + `server/vendor/stb/` | 6 | Server `read_image`; imported by `ui/app/services/Images.zig:6` (`build.zig:1001, 2153-2177`) | **Stays** in `ymir` | Break boundary violation: `../ymir-gui` already fetches `nothings/stb` in `build.zig.zon` and compiles its own `stb_png` library directly from it. |
| GUI tools (`tools/ui_lint.zig`, `ui_lint_allow.zon`, `testdata/{copied_tab,old_ui_call,raw_size}.zig`, `elements_bench.zig`, `profile_routes.zig`, `gui_idle.zig`, `gui_pacing_probe.zig`, `gui_scroll_probe.zig`, `icon_glyphs.zig`, `gate/headless_check.zig`, `gate/headless_fixture.zig`) | 13 | GUI lint, probes, benches, headless runner | **Goes** to `../ymir-gui` | Keeps `ymir/tools/` free of GUI/SDL/ymui targets. |
| `licenses/` (25 `THEME_LICENSES` vs server/TUI licenses) | 25 theme files go; rest stay | `THEME_LICENSES` (`build.zig:1771-1797`) belong to `ui/ymui/themes.zig` | **Split** | Move 25 theme licenses to `../ymir-gui/licenses/`; keep `uucode-*`, `tree-sitter-*`, `fff-LICENSE`, `zig-LICENSE` in `ymir`. |

### Exact `ui/tui/` import audit

Every non-`std`/`builtin`/local import currently in `ui/tui/`:

1. **`ymir_client`** (`app.zig:3`, `app_screen_test.zig:6`, `main.zig:7`, `oneshot.zig:13`,
   `oneshot_test.zig:7`, `screen.zig:4`, `usage_cli.zig`): stays in `ymir`.
2. **`ghostty-vt`** (`cells.zig:7`, `cells_test.zig:6`, `input.zig:11`, `paint_test.zig:6`,
   `app_screen_test.zig:5`): stays in `ymir` (`build.zig.zon` keeps `.ghostty`).
3. **`ymui`** (8 files):
   - Live TUI (`app.zig:7`, `input.zig:12`, `input_test.zig:6`, `renderer.zig:7`, `main.zig:6`):
     uses `ymui.event` (`EventList`, `Data`, `Key`, `Modifiers`) and (via `ymir_app`)
     `ymui.markdown` (`Inline`, `Lines`, `clip_utf8`).
   - Prototype-only (`paint.zig:7`, `paint_test.zig:7`, `renderer.zig` `present`/`run`,
     `main.zig` `--gallery`/`--bench`): uses `ymui.Context`, `ymui.Frame`, `ymui.command`,
     `ymui.cells`, `ymui.metrics`, `ymui.renderer`, `ymui.themes`, `ymui.gallery`,
     `ymui.TextField` (and pulls Clay). **None of these execute in the real TUI `app_loop`
     (`ui/tui/main.zig:182-232`).**
4. **`ymir_app`** (4 files):
   - `app.zig:4-6`: `status` (`MODE_SETTING`, `THINKING_SETTING`, `SETTINGS[...].values`,
     `Status`), `subagent_activity` (`NOW_BYTES_MAX`, `WorkflowState.parse`,
     `workflow_line`), `ProviderUsage` (`Clock`, `update`).
   - `screen.zig:3,5`: `markdown` (re-export of `ui/ymui/markdown.zig`) and `ProviderUsage`
     (`TEXT_BYTES_MAX`, `row_title`, `detail`).
   - `main.zig:215`: `ProviderUsage.Clock.read`.
5. **`state_store`** (`oneshot.zig:310`): calls `state_store.start_at(arena, io, environ_map)`
   only to read the `.launch` / `.git_root` preference from `ymir.db` or `state.json`.

---

## 2. The split and cross-repo contract

### What moves to `../ymir-gui`

- `ui/gui/` (including `testdata/headless/`, `icons/`, `fonts/`, `sherpa/`, C/ObjC/Metal glue)
- `ui/app/` (minus the 3 pure wire-data pieces moved into `ui/client/`)
- `ui/ymui/` (including `ui/ymui/kit/`, `ui/ymui/themes/`, `clay.c`, `testdata/`, minus
  `markdown.zig` which moves to `ui/client/markdown.zig`)
- `shared/io_threaded.zig`, `tools/threaded_patch.zig`, `shared/native_subscription.zig`
- `server/tests/gui_state.zig`
- GUI tools listed in Section 1 (`ui_lint`, `elements_bench`, `profile_routes`, `gui_idle`,
  `gui_pacing_probe`, `gui_scroll_probe`, `icon_glyphs`, `headless_check`, `headless_fixture`)
- GUI docs, metrics, `.agents/skills/ymir-ui/`, and the 25 theme license files (Section 4)
- `build.zig.zon` packages: `.clay`, `.sdl`, `.stb`, `.font_sans`, `.font_mono` (plus `wuffs`
  or `.ghostty` for `wuffs_c`)

### What stays in `ymir`

- `server/` (minus `server/tests/gui_state.zig`)
- `shared/` (minus `io_threaded.zig` and `native_subscription.zig`)
- `ui/client/` (extended with the pure wire-data types below)
- `ui/tui/` (real interactive TUI + oneshot CLI + usage CLI, decoupled from `ymui` and `ymir_app`)
- `tools/` (server/gate/release/lint tools, minus GUI tools)
- `sdk/`, `examples/`, non-GUI `docs/`, non-theme `licenses/`

### Decoupling `ui/tui/` from `ymui`, `ymir_app`, and `state_store` (no wrappers)

1. **`ymui.event` -> `ui/tui/event.zig`:** Move the terminal input event types (`Data`, `Key`,
   `Modifiers`, `EventList`, `describe`) directly into `ui/tui/event.zig` (dropping GUI-only
   pointer/drag variants). `ui/ymui/event.zig` stays in `../ymir-gui` for GUI gestures and
   pointer routing; neither wraps the other.
2. **`ymui.markdown` -> `ui/client/markdown.zig`:** `ui/ymui/markdown.zig` (1,771 lines)
   imports only `std`. Moving it into `ui/client/markdown.zig` (re-exported on `ymir_client`)
   lets both `ui/tui/screen.zig` and `../ymir-gui` parse agent markdown with one parser and
   zero drift.
3. **`ymir_app` data -> `ui/client/`:**
   - Move `ui/app/ProviderUsage.zig` (837 lines; imports only `std` and `ymir_client`) directly
     into `ui/client/provider_usage_state.zig` (or merge with `ui/client/provider_usage.zig`).
   - Extract the pure non-drawing status state (`Status`, `MODE_SETTING`, `THINKING_SETTING`,
     `SETTINGS` metadata, `set_stats`, `update_stats`, `set_setting`, `thinking_options`) from
     `ui/app/layouts/status/status.zig` into `ui/client/status.zig`. `../ymir-gui`'s `ui/app/layouts/status/status.zig`
     imports that state directly instead of duplicating it.
   - Extract `NOW_BYTES_MAX`, `WorkflowState`, and `workflow_line` from
     `ui/app/pages/chat/subagents/subagent_activity.zig` into `ui/client/workflow_status.zig`.
4. **Delete TUI Clay prototype:** Delete `ui/tui/paint.zig`, `ui/tui/paint_test.zig`, the 3
   unreferenced `ui/tui/testdata/app_*.txt` snapshots, and the `--gallery`/`--bench` branches
   of `ui/tui/main.zig`. Remove `ymui.Frame`/`present`/`run_frame` from `ui/tui/renderer.zig`,
   keeping only `Tty` lifecycle, capability probe, signal handling, and `wait` + `input.Parser`
   polling that `app_loop` actually uses. Result: `ymir` drops `.clay` from `build.zig.zon`
   and compiles zero `ymui` code.
5. **`state_store.start_at` -> `ui/tui/start_at.zig`:** Replace `ui/tui/oneshot.zig:310`'s
   import of `ui/gui/state_store.zig` with a small (~60-line) reader in `ui/tui/start_at.zig`
   using `state_db` (`shared/store.zig`) and `state_paths` (`shared/state_paths.zig`) to read
   only the `"start_at"` field from `ymir.db`'s `kv` table (`key = "state"`) or `state.json`.
   This breaks the last link from `server/src/main.zig` -> `oneshot` -> `ui/gui/state_store.zig`.

### How `../ymir-gui` consumes wire client and shared types

**Decision: Zig `build.zig.zon` path dependency `.ymir = .{ .path = "../ymir" }` exposing
public modules from `ymir/build.zig` (`b.addModule(...)`). Do not copy `ui/client/` or
`shared/`.**

Why a path dependency wins over copying:

- **Zero drift risk:** `ui/client/wire.zig`, `docs/api/schema-v1.json` (and its FNV-1a
  `WIRE_ID` hash at `build.zig:982`), `ui/client/timeline.zig`, `shared/schema.zig`,
  `shared/store.zig`, `shared/state_paths.zig`, and `shared/pty.zig` have one source of truth
  in `ymir`. Any wire or `ymir.db` schema change surfaces immediately as a compile error in
  `../ymir-gui` instead of a silent runtime mismatch.
- **Zero GUI cost on `ymir`:** Dependency direction is strictly one-way (`../ymir-gui` ->
  `../ymir`). `ymir` never references `../ymir-gui` in `build.zig` or `build.zig.zon`.
- **Real-host GUI tests keep working:** `../ymir-gui` calls
  `const ymir = b.dependency("ymir", .{ .target = target, .optimize = optimize });` and gets
  both the public modules (`ymir.module("ymir_client")`, `pty`, `state_db`, `state_paths`,
  `safe_root`, `ymir_version`, and `ymir_server` for `gui_state.zig` only) AND the server
  binary (`ymir.artifact("ymir-server")`) for `HostConnection`, `live_subagents_test`, and
  `headless` runs.
- **Zig package detail to fix in Slice A:** `ymir/build.zig.zon:112-118` currently sets
  `.paths = .{ "build.zig", "build.zig.zon", "server", "shared", "ui" }`. Add `"docs/api"`
  (for `@embedFile("docs/api/schema-v1.json")` at `build.zig:982`) — and `"sdk"`,
  `"examples"`, `"docs/configuration.md"` if `ymir_server` is built through the package — so
  `ymir` is a self-contained Zig package both as a sibling `.path` and when archived/pinned.
- **CI portability:** CI checks out `ymir` and `ymir-gui` as sibling directories (`../ymir`
  and `../ymir-gui`), keeping `build.zig.zon` identical between local dev and CI. Tagged
  releases of `ymir-gui` can optionally pin a `ymir` tarball URL + hash if ever built alone.

---

## 3. `build.zig`, `build.zig.zon`, gate, restart, and release audit

`build.zig` currently contains 183 lines referencing `gui` or `ymui`. Every option, package,
step, artifact, and tool affected by the split:

### `build.zig` options & `build.zig.zon` dependencies

| Location | Item | Becomes |
| --- | --- | --- |
| `build.zig:13-14` | `-Dgui` (`gui_option`, `gui_enabled`) | **Deleted** from `ymir`; always enabled in `../ymir-gui`. |
| `build.zig:420-422` | `-Dgate_case_jobs` | **Deleted** from `ymir`; moves to `../ymir-gui` gate if needed. |
| `build.zig:613-614, 804, 817-822, 889` | `-Drelease_gui_debug` | **Deleted** from `ymir`; moves to `../ymir-gui` release tool. |
| `build.zig:1630-1635` | `-Dheadless_jobs`, `-Dheadless_times` | **Moved** to `../ymir-gui/build.zig`. |
| `build.zig.zon:50-53` | `.clay` | **Moved** to `../ymir-gui/build.zig.zon`. |
| `build.zig.zon:59-81` | `.sdl`, `.stb`, `.font_sans`, `.font_mono` | **Moved** to `../ymir-gui/build.zig.zon`. |
| `build.zig.zon:82-85` | `.ghostty` | **Stays** in `ymir` (used by `shared/pty.zig` and `ui/tui/`). |

### `build.zig` steps, modules, and artifacts

| Location | Step / module / artifact | Becomes |
| --- | --- | --- |
| `build.zig:348-353` | `icon_glyphs` (`tools/icon_glyphs.zig` on `ui/gui/icons/lucide.ttf`) | **Moves** to `../ymir-gui`. |
| `build.zig:532-543, 558-563` | `ui_lint`, `ui_lint_test` (wired into `check` and `test`) | **Moves** to `../ymir-gui`. |
| `build.zig:666-674` | `test_gui`, `test_app`, `test_ymui` (via `impact.Root`) | **Removed** from `ymir`; `impact.Root` becomes `{ server, client, tui, tools }`. |
| `build.zig:725-736` | `check_windows` (`zig build check -Dgui -Dtarget=x86_64-windows`) | **Updated** in `ymir`: drop `-Dgui` (checks server + client + tools for Windows). `../ymir-gui` gets its own `check_windows`. |
| `build.zig:897-917, 1022, 1032, 1059-1061` | `settings_store` (`ui/gui/state_store.zig`) & its tests | **Moves** to `../ymir-gui`. |
| `build.zig:945-957, 1754-1764` | `ymui` module, `link_clay`, `share/licenses/clay/LICENSE.md` | **Moves** to `../ymir-gui`. |
| `build.zig:952-956, 986-988, 1264-1266` | `ui_test` step | **Slimmed** in `ymir` to run `client_test` + `tui_test` only (or renamed `client_test`/`tui_test`). |
| `build.zig:960-990` | `ymir_client` module | **Stays** and remains exported via `b.addModule("ymir_client", ...)`. |
| `build.zig:993-1020` | `ymir_app` (`app`, `app_test`) | **Moves** to `../ymir-gui`. |
| `build.zig:1034-1044` | `oneshot` (`ui/tui/oneshot.zig`) | **Stays** in `ymir`; drop `state_store` import, add `state_db` + `state_paths` for `start_at.zig`. |
| `build.zig:1046-1058` | `interoperability` (`server/tests/gui_state.zig`) | **Moves** to `../ymir-gui`. |
| `build.zig:1080-1119` | `profile_routes` (`tools/profile_routes.zig`) | **Moves** to `../ymir-gui`. |
| `build.zig:1121-1138` | `bench_elements` (`tools/elements_bench.zig`) | **Moves** to `../ymir-gui`. |
| `build.zig:1143-1154` | `if (!gui_enabled)` `ui/print_main.zig` -> `bin/ymir` | **Removed** when `ui/tui/main.zig` owns `bin/ymir` unconditionally (lesson 368). |
| `build.zig:1163-1269` | `tui`, `tui_test`, `restore_fixture`, `ymir-tui`, `run_tui` | **Stays** in `ymir`; drop `ymui`, `ymir_app`, `state_store`, and `THEME_LICENSES` installs (lines 1254-1258); emit `bin/ymir` (lesson 368). |
| `build.zig:1272-1697` | `UiModules`, `add_gui`, `GuiInstall`, `install_gui`, `gui`, `run_gui`, `headless`, `gui_cache_test`, `composer_drop_test`, `tab_paint_test`, `gui_scroll_probe`, `gui_pacing_probe`, `gui_idle`, and all 11 GUI test roots | **Moves** to `../ymir-gui/build.zig` (binary renamed `ymir` -> `ymir-gui`). |
| `build.zig:1703-1750` | `io_threaded_module`, `fonts_module` | **Moves** to `../ymir-gui/build.zig`. |
| `build.zig:1769-1797` | `GUI_WINDOWS_STACK_BYTES`, `THEME_LICENSES` | **Moves** to `../ymir-gui/build.zig`. |
| `build.zig:1814-1825, 1877-1908` | `GATE_TEST_ROOTS` `"headless_check"` & its `sqlite`/`state_db` wiring | **Moves** to `../ymir-gui`. |
| `build.zig:1942-1970, 1994-1997` | `TOOL_ROOTS` / `SAFE_ROOT_TOOLS` (`gui_pacing_probe`, `gui_scroll_probe`, `gui_idle`, `icon_glyphs`) & `ApplicationServices` link | **Moves** to `../ymir-gui`. |

### Gate, lint, and test-selection tools (`tools/`)

| File:line | Current behavior | After split |
| --- | --- | --- |
| `tools/gate/gate.zig:38-46, 513-536` | 7 steps: `disk`, `fetch`, `fmt`, `test` (with `-Dgui`), `conformance`, `doc_check`, `headless` (`-Dgui -Doptimize=ReleaseSafe`). | 6 steps in `ymir`: `disk`, `fetch`, `fmt`, `test` (no `-Dgui`), `conformance`, `doc_check`. Drop `.headless`, `--case-jobs`, `headless_times`. `../ymir-gui` owns its own GUI gate (`fmt`, `check`, `test`, `headless`). |
| `tools/gate/headless_check.zig`, `tools/gate/headless_fixture.zig` | Runs 297 scripts in `ui/gui/testdata/headless/`. | **Move** to `../ymir-gui/tools/gate/`. |
| `tools/gate/smoke.zig:26, 146, 216-247, 899-1035, 1238-1380` | Runs server + TUI + `ymir -p` + GUI headless captures (`ui/gui/testdata`) + GUI `--conformance`. | **Keep** server, TUI, and `ymir -p` smoke checks in `ymir`; delete `gui_run`, `gui_captures`, `gui_runs` (move GUI capture smoke to `../ymir-gui`). |
| `tools/gate/doc_check.zig:165-175` | Validates headings of `docs/gui.md` and `docs/gui-parity.md`. | **Remove** those two entries from `ymir`; validate them in `../ymir-gui`. |
| `tools/test_impact.zig:4, 25-48, 82-89` | Maps `ui/gui/`, `ui/app/`, `ui/ymui/`, `server/tests/gui_state.zig`, `shared/io_threaded.zig` to `.gui`/`.app`/`.ymui`. | **Shrink** `Root` to `enum { server, client, tui, tools }` and delete GUI path mappings. |
| `tools/verify_table.zig:50-52, 743-744, 904-905` | Lists `ui/ymui kit`, `ui/app`, `gui` areas and appends `-Dgui` to `check:`. | **Remove** GUI/app/ymui areas and `-Dgui` formatting. |

### Restart and release steps (does `zig build restart` build the GUI today?)

**Yes.** Today `tools/gate/restart.zig` builds and launches the GUI unconditionally:

- `tools/gate/restart.zig:39` defines `GUI_NAME` (`ymir` / `ymir.exe`).
- `tools/gate/restart.zig:689-693` (`release_complete`) requires both `ymir-server` and `ymir`
  to reuse a cached `release-SHA` folder.
- `tools/gate/restart.zig:744-747` (`build_release`) runs
  `zig build install gui -Doptimize=ReleaseFast -Dgui -p staging -jN`.
- `tools/gate/restart.zig:327-359, 437-455` stops the running host + connected GUI windows via
  wire `x-ymir/host/shutdown` (`close_clients: true`), starts `ymir-server --host`, and calls
  `spawn_gui_detached` to launch `ymir`.
- `ui/gui/rebuild_job.zig:1-35` (in-app "Rebuild & reload") runs `zig build` in
  `gui_build_options.source_root` (`build.zig:1405-1406`).

**What each becomes:**

- **`ymir` `zig build restart` / `stop` (`tools/gate/restart.zig`, `build.zig:438-477`):**
  Builds `zig build install -Doptimize=ReleaseFast -p staging -jN` (`ymir-server`, `ymir`
  TUI/CLI, `libfff_c.*`). `release_complete` checks `ymir-server` + `ymir`. Applies atomically
  to `DIR/current`, stops the running host via `x-ymir/host/shutdown` (cleanly disconnecting
  all wire clients, both TUI and GUI), and starts `ymir-server --host` detached. Never compiles
  or spawns `ymir-gui`.
- **`../ymir-gui` `zig build restart` + `ui/gui/rebuild_job.zig`:**
  Builds `ymir-gui` (`ReleaseFast`) in `../ymir-gui`, installs it into its own release folder
  (or beside `ymir-gate/current/ymir-gui`), and relaunches `ymir-gui` against the running
  `ymir-server` over the wire — no server rebuild or host restart needed for GUI-only changes.
- **`ymir` `zig build release` / `release_dry` / `release_all` (`build.zig:798-895`,
  `tools/release/main.zig`, `tools/release/plan.zig:199-201, 305-404, 471-478`):**
  Drops `--gui`, `--gui-debug`, `GUI` binary/licenses (`SDL`, `stb_truetype`, `font_sans`,
  `font_mono`, `lucide`, `JetBrains-icons`, `octicons`, `clay`, 25 `THEMES`), and ships
  `ymir-server`, `ymir` (TUI/CLI), and `libfff_c.*` with server + TUI licenses.
- **`../ymir-gui` `zig build release`:**
  Builds `ymir-gui-<VERSION>-<OS>-<ARCH>.zip` with `ymir-gui` and its GUI licenses (see Open
  Question #2 on whether desktop zips bundle `ymir-server` + `libfff_c` or ship standalone).

---

## 4. Docs, skills, rules, and lessons

### Updated in `ymir`

| Path | Change |
| --- | --- |
| `AGENTS.md:9, 23` | Point GUI work to `../ymir-gui`; narrow or drop `ymir-ui` skill rule (TUI-only or moved to `../ymir-gui`). |
| `docs/development.md:24, 87, 141-149` | Drop `-Dgui`, `headless`, and GUI restart prose; update gate step list to the 6 server/TUI steps. |
| `docs/testing.md:42` | Remove headless GUI journey tier (moves to `../ymir-gui/docs/testing.md`). |
| `docs/gate.md:19-34, 46, 59, 65-85` | Remove `-Dgui`, `headless`, `headless-times.txt`, `-Dgate_case_jobs`, and GUI build/launch from `restart`. |
| `docs/release.md:19, 27`, `docs/install.md`, `THIRD_PARTY.md`, `docs/backlog.md` | Remove `-Dgui`, `-Drelease_gui_debug`, and GUI third-party entries (`SDL`, `stb_truetype`, `clay`, fonts, icons, themes, `sherpa-onnx`). |
| `docs/architecture/primitives.zon:15-16, 218-272, 280, 301-303` | Remove primitives `ymui_kit` (`ui/ymui/`), `app_screens` (`ui/app/`), and `gui_sdl` (`ui/gui/`). Keep `wire_client` (`ui/client/`) and `tui_client` (`ui/tui/`). Update `wire_only_clients` to name `ui/tui`, `ui/client`, and external `../ymir-gui`. |

### Moved to `../ymir-gui`

- **Product & kit docs (7):** `docs/gui.md`, `docs/gui-parity.md`, `docs/gui-gaps.md`,
  `docs/view-state.md`, `docs/ymui-elements.md`, `docs/ymui-kit.md`, `docs/ymui-style-guide.md`.
- **Design & profiling docs (7):** `docs/design/gui-gaps-lanes.md`, `docs/design/ui-audit-1204.md`,
  `docs/design/ymui-gpui-study.md`, `docs/design/ymui-phase2.md`, `docs/design/prof1/` (3 files).
- **GUI metrics (15):** `docs/metrics/gui-render.md`, `docs/metrics/gui-window/` (14 files).
- **Skill (2):** `.agents/skills/ymir-ui/SKILL.md` and `.agents/skills/ymir-ui/references/audit.md`
  (almost all rules are s1/s2 pixel ink/kit captures; keep a short TUI cell note in `ymir`'s
  `docs/testing.md` if needed instead of carrying the pixel-audit skill).
- **Lessons (`docs/lessons/`):**
  - 32 files under `docs/lessons/` cite `ui/gui`, `ui/app`, or `ui/ymui`.
  - Pure GUI topic folders **move** to `../ymir-gui/docs/lessons/` and delete from `ymir`:
    `gui/`, `gui-bugs/`, `ui/`, `ui-backlog/`, `ui-rules-builtin/`, `sidebar-role-icons/`,
    `right-panel-one-tab-strip/`, `menu-row-gap-and-hover-inset/`, `nets-ui-tabs-and-sidebar/`,
    `settings-is-a-modal/`, `settings-agent-choice-removed/`.
  - GUI-citing files under `docs/lessons/decisions/` (and `performance/`) are **copied** into
    `../ymir-gui/docs/lessons/` so GUI agents keep the full decision record, while `ymir`
    retains its chronological `docs/lessons/decisions/` log (including lesson 369).

---

## 5. History migration (plain Git, no Perl or Python)

**Rule:** Never rewrite `ymir` history. `ymir` deletes the moved paths in one normal commit
after `../ymir-gui` builds and passes.

**Method:** Built-in C `git fast-export` with `<pathspec>...` piped directly into
`git fast-import` in `../ymir-gui` (verified on `git version 2.56.1`:
`git fast-export [<options>] [<revision-range>] [[--] <path>...]`):

```text
git init ../ymir-gui
git -C ymir fast-export --signed-tags=strip --signed-commits=strip main -- \
    ui/gui ui/app ui/ymui \
    shared/io_threaded.zig shared/native_subscription.zig \
    server/tests/gui_state.zig \
    tools/ui_lint.zig tools/ui_lint_allow.zon \
    tools/testdata/copied_tab.zig tools/testdata/old_ui_call.zig tools/testdata/raw_size.zig \
    tools/elements_bench.zig tools/profile_routes.zig \
    tools/gui_idle.zig tools/gui_pacing_probe.zig tools/gui_scroll_probe.zig \
    tools/icon_glyphs.zig tools/threaded_patch.zig \
    tools/gate/headless_check.zig tools/gate/headless_fixture.zig \
    docs/gui.md docs/gui-parity.md docs/gui-gaps.md docs/view-state.md \
    docs/ymui-elements.md docs/ymui-kit.md docs/ymui-style-guide.md \
    docs/design/gui-gaps-lanes.md docs/design/ui-audit-1204.md \
    docs/design/ymui-gpui-study.md docs/design/ymui-phase2.md docs/design/prof1 \
    docs/metrics/gui-render.md docs/metrics/gui-window \
    .agents/skills/ymir-ui \
    <25 theme license paths and GUI lesson folders> \
  | git -C ../ymir-gui fast-import
git -C ../ymir-gui checkout main
```

Why `git fast-export <path>... | git fast-import` over `git subtree split`:

- **Pure C Git:** No Perl, no Python (`git-filter-repo`), no deprecated `git filter-branch`,
  and no `git-subtree.sh` shell script.
- **Multi-path in one pass:** `git subtree split` accepts only one `--prefix` at a time, so
  splitting `ui/` plus scattered `tools/`, `docs/`, `.agents/skills/ymir-ui/`, and `licenses/`
  would require either multiple unrelated-history merges or losing history for tools and docs.
  `fast-export` preserves commit messages, authors, dates, and topology across every moved path
  in a single stream.
- **Exact verification:** Immediately after `fast-import`, compare every imported file in
  `../ymir-gui` byte-for-byte against `ymir@main` (zero diff), and record the exact `ymir`
  source commit SHA in the first setup commit of `../ymir-gui`.
- **Optional path tidying:** Keeping `ui/gui`, `ui/app`, `ui/ymui` during import makes the
  byte-for-byte check trivial; if desired, a single follow-up `git mv` commit in `../ymir-gui`
  can shorten them to `gui/`, `app/`, `ymui/` while preserving `git log --follow`.
- **Cleanup in `ymir`:** In Slice B, `git rm -r` removes all moved paths from `ymir` in **one
  commit** whose message cites the `../ymir-gui` import commit and lesson 369.

---

## 6. Execution slices and estimated time savings

Each slice leaves both repositories green on its own.

### Slice A — Create `../ymir-gui` and make it build and pass against `../ymir`

1. **Additive prep in `ymir` (nothing deleted yet):**
   - Export `pty`, `state_db`, `state_paths`, `safe_root`, `ymir_version` via `b.addModule` in
     `ymir/build.zig` (alongside existing `ymir_client` and `ymir_server`).
   - Add `"docs/api"` (and package-embedded assets needed by `ymir_server`) to
     `ymir/build.zig.zon`'s `.paths`.
   - Move `ProviderUsage.zig`, pure `status` state, pure `workflow_status` formatting, and
     `markdown.zig` into `ui/client/` (keeping thin re-exports in `ui/app/` / `ui/ymui/` until
     Slice B so `ymir` stays green).
   - Add `ui/tui/start_at.zig` and switch `ui/tui/oneshot.zig:310` off `ui/gui/state_store.zig`.
2. **Bootstrap `../ymir-gui`:**
   - Run the `git fast-export | git fast-import` history migration (Section 5) and verify zero
     file delta against `ymir@main`.
   - Add `../ymir-gui/build.zig` and `../ymir-gui/build.zig.zon` with
     `.ymir = .{ .path = "../ymir" }` plus `.clay`, `.sdl`, `.stb`, `.font_sans`, `.font_mono`,
     and `wuffs_c`. Emit binary **`ymir-gui`**.
   - Replace `ui/gui/file_reveal.zig`'s `project_paths` (`server/src/search/confine.zig`) call
     with a local regular-file containment check; compile `stb_png` from `../ymir-gui`'s own
     `.stb` package.
   - Wire `check`, `test`, `headless`, `ui_lint`, `gui_cache_test`, `tab_paint_test`,
     `composer_drop_test`, `bench_elements`, `gui_idle`, `gui_scroll_probe`,
     `gui_pacing_probe`, `icon_glyphs`, and `check_windows` in `../ymir-gui/build.zig`.
3. **Slice A checks:**
   - In `ymir`: `zig build check`, `zig build ui_test`, `zig build doc_check`.
   - In `../ymir-gui`: `zig build check`, `zig build test`, `zig build` (emits `bin/ymir-gui`),
     `zig build headless -Doptimize=ReleaseSafe`.

### Slice B — Cut the GUI from `ymir` (`build.zig`, `ui/tui`, gate, docs)

1. **Decouple `ui/tui/`:**
   - Add `ui/tui/event.zig` and switch `ui/tui/{app,input,input_test,renderer,main}.zig` off
     `ymui`.
   - Switch `ui/tui/{app,screen,main}.zig` to import `ProviderUsage`, `status`,
     `workflow_status`, and `markdown` from `ymir_client`.
   - Delete `ui/tui/paint.zig`, `ui/tui/paint_test.zig`, 3 unused `ui/tui/testdata/app_*.txt`
     files, and `--gallery`/`--bench` from `ui/tui/main.zig`; slim `ui/tui/renderer.zig`.
   - Emit `bin/ymir` from `ui/tui/main.zig` (lesson 368) and delete `ui/print_main.zig`.
2. **One deletion commit in `ymir`:**
   - `git rm -r` all moved paths (`ui/gui`, `ui/app`, `ui/ymui`, `shared/io_threaded.zig`,
     `shared/native_subscription.zig`, `server/tests/gui_state.zig`, GUI `tools/*`, GUI
     `docs/*`, `.agents/skills/ymir-ui`, 25 theme `licenses/*`, pure-GUI `docs/lessons/*`).
   - Strip GUI options, deps, modules, steps, and gate/lint hooks from `build.zig`,
     `build.zig.zon`, `tools/gate/{gate,smoke,doc_check}.zig`, `tools/test_impact.zig`,
     `tools/verify_table.zig`, `docs/architecture/primitives.zon`, `AGENTS.md`, and operational
     docs (Sections 3 and 4).
3. **Slice B checks:**
   - In `ymir`: `zig build check`, `zig build test`, `zig build smoke`, `zig build doc_check`,
     `zig build primitives_classify`, `zig build diff_lint -Dbase=main`, and
     `zig build gate -- HEAD` (confirms zero GUI compilation or SDL/Clay/font fetches).
   - In `../ymir-gui`: `zig build check`, `zig build test`, `zig build` (confirms `../ymir-gui`
     builds cleanly against the stripped `../ymir`).

### Slice C — Restart, rebuild-and-reload, and release flow for both binaries

1. **In `ymir`:**
   - Update `tools/gate/restart.zig`: build `ymir-server` + `ymir` + `libfff_c.*` (no `-Dgui`,
     no `GUI_NAME` check, no `spawn_gui_detached`), stop host over the wire, switch `current`,
     start `ymir-server --host`.
   - Update `tools/release/{main,plan}.zig` and `build.zig:add_release`: remove `--gui`,
     `--gui-debug`, and GUI licenses; ship `ymir-server`, `ymir`, and `libfff_c.*`.
   - Update `docs/gate.md`, `docs/release.md`, `docs/install.md`.
2. **In `../ymir-gui`:**
   - Add `zig build restart` (builds ReleaseFast `ymir-gui` and relaunches it against the
     already-running `ymir-server` over the wire).
   - Update `ui/gui/rebuild_job.zig` to rebuild `../ymir-gui` and reload `ymir-gui` without
     assuming `ymir-server` lives in the same checkout.
   - Add `zig build release` / `release_dry` producing `ymir-gui-<VERSION>-<OS>-<ARCH>.zip`
     with GUI licenses and `SHA256SUMS`.
3. **Slice C checks:**
   - In `ymir`: `zig build check`, `zig build test -Dfilter=restart`,
     `zig build test -Dfilter=release`, `zig build release_dry`,
     `zig build restart -Dbuild_only`, `zig build doc_check`.
   - In `../ymir-gui`: `zig build check`, `zig build test`, `zig build release_dry`,
     `zig build restart -Dbuild_only`.

### Estimated time saved on `ymir` check and gate

Grounded in the measured `gate-909c6eb4` breakdown in `docs/design/test-suite-value.md`
(Zig 0.17.1, `-j2`, macOS, isolated clone; no new builds run for this estimate):

| Workflow | Before split | After split (est.) | Estimated saving | What is removed |
| --- | ---: | ---: | ---: | --- |
| `zig build gate` — `headless` step | 1,207 s (20:07) | 0 s | **1,207 s (20:07)** | Entire ReleaseSafe GUI + SDL3 build and 299 headless scripts (144 pass / 154 skip). |
| `zig build gate` — `test` step | 1,398 s (23:18) | ~960–1,020 s (~16–17 min) | **~380–440 s (~6–7 min)** | 15 GUI/app/ymui/lint/tool test roots (~194 s compile, ~200–320 s run, incl. `ui/app` 53 s/60 s and `tab_paint_test` 18 s/120–240 s), plus SDL3/Clay/stb_truetype/fonts builds. |
| `zig build gate` — `fetch`, `fmt`, `conformance`, `doc_check` | ~1,103 s (18:23) | ~1,100 s (~18:20) | ~3 s | Slightly fewer files for `fmt` and `fetch`. |
| **Total `zig build gate`** | **~3,709 s (61:49)** | **~2,060–2,120 s (~34–35 min)** | **~1,590–1,650 s (~26.5–27.5 min, ~43–45%)** | Zero GUI compile/test/headless work in `ymir`. |
| `zig build check` (no `-Dgui`, cold/branch switch) | Server + TUI + `ymui` + `ui/app` + `state_store` + `gui_state` + `ui_lint` + 5 GUI tools | Server + `ymir_client` + TUI + non-GUI tools | **~15–25 s** | Drops ~515 `.zig` files, Clay C lib, `ui_lint` execution, `headless_check`, and 4 GUI tools. |
| `zig build check -Dgui` (integration check) | Above + SDL3/stb_truetype headers + `ui/gui` + `profile-routes` | Replaced by plain `zig build check` | **~40–65 s** | Eliminates `-Dgui` check mode entirely; ~1–2 GB lower peak RAM. |
| `zig build restart` (cold ReleaseFast) | Server + TUI + ReleaseFast SDL3 + GUI + fonts | Server + TUI (`ymir`) + `libfff_c` | **~60–180 s** | No ReleaseFast SDL3 C compile or GUI link on server restarts. |

---

## 7. Open questions for the user

1. **TUI/CLI merge timing (lesson 368):** Should Slice B rename `ymir-tui` to `ymir` and
   retire `ui/print_main.zig` in the same slice, or keep `ymir-tui` + `ui/print_main.zig`
   during Slice B and merge them in a separate follow-up?
2. **Desktop release packaging (Slice C):** Should `ymir` and `../ymir-gui` ship two
   independent release zips (`ymir-<VER>-<OS>-<ARCH>.zip` and
   `ymir-gui-<VER>-<OS>-<ARCH>.zip`), or should `../ymir-gui`'s release bundle `ymir-server` +
   `libfff_c` beside `ymir-gui` so desktop (especially Windows, which has no TUI) users still
   get a single zip?
3. **Standalone `../ymir-gui` CI / pinning:** Is checking out `../ymir` and `../ymir-gui` side
   by side in CI acceptable so `build.zig.zon` stays `.path = "../ymir"` everywhere, or should
   tagged `ymir-gui` releases pin a `ymir` archive URL + hash?
4. **Deleting `ui/tui/paint.zig` and `--gallery`/`--bench`:** Confirmed that the live
   interactive TUI (`ui/tui/app.zig` + `ui/tui/screen.zig`) does not use Clay or
   `ui/tui/paint.zig`. Confirm removing `paint.zig`, `paint_test.zig`, `--gallery`, `--bench`,
   and the 3 unreferenced `ui/tui/testdata/app_*.txt` files in Slice B so `ymir` drops Clay
   completely.
5. **Restart ergonomics across repos:** When `zig build restart` runs in `ymir`, it stops the
   old `ymir-server` (disconnecting any open `ymir-gui`) and starts the new `ymir-server`.
   Should `ymir`'s `restart` stop there (leaving the user to relaunch or reconnect `ymir-gui`),
   or should it optionally spawn an already-installed `ymir-gui` if found beside `current`?
