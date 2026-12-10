# Backlog: work that is not essential

This list holds the work that the Zig ymir does not need to be usable. Each item names its size (S, M, L)
and the decision or the default that is on file. Do these items with the Zig ymir itself.

Last update: 2026-11-23.

## User interface

- **Windows TUI** (M). On Windows only the GUI is the target now. The user may build the TUI with the Zig
  ymir, as a performance test of it. Missing parts: the console API, VT mode, resize, Ctrl+C.
- **Screen reader tree** (L). Build a tree each frame from the elements that have a semantic role. Add a
  platform adapter (NSAccessibility on macOS, UIA on Windows) and a diff between frames. Also missing: a name
  for icon buttons, a stored on and selected state, and a name for a text field without a placeholder.
- **GUI fonts for CJK and emoji** (M). Today these draw as a tofu box of the right width.
- **GUI image commands** (S). They draw a plain fill.
- **GUI role sizes** (S). The sizes are fixed.
- **Diff toolbar ink check** (S, not a release blocker). `diff-size-changes-ink-px` at 1×
  expects 56×14 but measures 56×13 on Mocha. At 2× it measures the expected 111×26.
  The top of `h` has identical mask and atlas bytes (118 → 127) in both renderers. On the
  reference GPU, changing only the palette moves that pixel below the RGB midpoint. The
  candidate 1× pixel at (1402,74) and the 2× pixel at (1743,161) have the same ink, ground
  and final RGB (114,118,139). Counting both recovers the top row but widens the 2× label
  to 112 pixels. Keep the original check and records. A future fix needs pre-blend coverage
  or an equivalent reference measurement, not a looser RGB cutoff. Tracked in `../ymir-gui`.
- **Timeline paging** (L). Fetch only the visible window of a very long session from the server.
- **`x-ymir/lua_display`** (L). A decision skips it.
- **Settings palette UX** (S). A choice closes the palette. The better match comes first, a command or a
  setting; a tie keeps the commands first. Up and Down wrap at the ends.
- **Real-terminal checks**. Test kitty (OSC 66, mode 2027, Shift+Enter) and Ctrl+Z in a real shell.
- **A person looks at the GUI**. Check the themes, the tofu, the shapes and the `--font-scale` captures.

## Server

- **Shell policy**. Names resolved outside the checked source are not seen. This includes inherited functions,
  aliases and changes to executable lookup. Enforce the boundary at execution as well as during parsing.
- **Histogram diff** (M). It gives more readable patches. It is slower on typical edits in ReleaseFast, so
  Myers stays. The branch `ymir/yw_9114bfcadd91cf24` keeps the work.
- **Codex CLI as a backend** (M, implemented; pending policy review). `codex/<model>` runs through
  `codex app-server --stdio --strict-config` with `agents.enabled=false`, `features.multi_agent=false`,
  `features.multi_agent_v2=false`, and native shell/apps/hooks/plugins/web-search disabled before the
  first turn (`docs/design/codex-backend.md`).
- **H22 rare gap** (S). A notice skips the hold, but a restart reloads its run as held. If its told mark
  fails, the notice goes only at the next restart.
- **`run_summary` table** (S). Nothing fills it.
- **`files/*` methods in schema-v1**. These wait for a spec update.
- **`worker_quota_confirm`** (L). The default is A: leave it as it is.
- **Masking on the Claude child** (M). The default is A: do as the reference server does. Option B: hide the
  granted secret files from the Claude sandbox, and add `Read(//path)` deny entries.
- **Masking env file on Windows** (M). It is plain text.
- **PNG decode memory** (S). A hostile 8192 x 8192 file can use about 1 GiB. Lower `FILE_BYTES_MAX`.
- **`update --install` memory** (S). `std.zip` reads the whole archive into memory, up to 256 MiB. Use a
  streaming unpack.
- **Line diff budget** (S). No test uses a real-size input of 4 000 000 compares.
- **`choices` in settings/schema** (S). This needs a spec update. Today the client keeps its own lists.

## Release and platforms

- **SQLite on macOS** (S). The decision is C: leave it as it is. macOS links the system SQLite and needs
  3.51.0 or later, so macOS 15 and older cannot run the server. Options: A, build SQLite into the binary on
  macOS too; B, lower the minimum.
- **Linux and Windows runtime checks**. Today these are cross type checks only.
- **Real release** (M). Do a ReleaseFast build, then `update --check` and `update --install` against
  GitHub, and the Windows binary swap.
- **Licence audit of the Windows runtime** (S). Check what mingw-w64 links in.
- **`SECURITY.md` report channel** (S). It is an open placeholder that the user fills.
- **Long markdown table rows** (S). Some rows in `docs/quickstart.md`, `docs/install.md`, `docs/scripts.md`
  and `THIRD_PARTY.md` are wider than 120 columns.
- **Font subset** (S). A subset of an OFL font is a modified version. The reserved name "Source" then needs
  a new name.

## Tooling and housekeeping

- **AST search, declarative rules, and impact measurement** (M). Add native Zig Tree-sitter structural
  search under `server/src/syntax/` (exposed as the scout `ast` op and codemode `ast_search{}` with
  S-expression queries, `inside`/`not_inside`/`any`/`all`, and literal pre-filtering) and declarative
  project rules (`.ymir/rules/*.zon` with actionable replacement guidance, companion shortcut bans, and
  no inline suppressions). Wire per-file rule checks into `check{paths={...}}`
  (`server/src/codemode/check_items.zig`) and `zig build ast_lint` / subagent `accept`. Measure before
  enabling by default: native latency microbench (< 5 ms/file, < 150 ms repo scan) plus paired A/B/C
  runs tracking 0-violation completion, hidden-rule shortcut counts, rounds/tool calls/first-edit
  position, rework rate, and cost per clean pass.
- **Smoke log** (S). With `> file 2>&1`, the build runner writes stderr at offset 0 and hides the first ok
  lines. A pipe shows all of them.
- **Gate without `YMIR_FFF_LIB`** (S). The gate does not test the fff search backend.
- **libfff copy on another volume** (S). No test covers it.
- **Deprecated `std.StringArrayHashMapUnmanaged`** (S). The Zig 0.17.1 std marks this alias "Deprecated;
  use `array_hash_map.String`" (`lib/std/std.zig:43`; line 44 defines it as `array_hash_map.String`). On
  2026-11-23, `git grep` finds 7 uses, all in `server/` and none in `ui/`:
  `server/src/agent/file_undo.zig` (3), `server/src/codemode/codemode_test.zig` (1),
  `server/src/codemode/revert.zig` (1), `server/src/scout/query.zig` (1) and
  `server/src/syntax/census.zig` (1). Replace each with `std.array_hash_map.String`. The two names are the
  same type, so there is no behavior change.
- **`zig-pkg` per worktree** (S). The default is B: leave it as it is. Each worktree fetches about 260 MB.
- **Old worktrees and `/tmp`**. `yw_46b5c27d003cf985` is not merged and has 7 uncommitted files.
  `yw_5898a29a23a006af` has no unique work and can go. `/tmp/aud`, `/tmp/yp0` and `/tmp/p9probe-o` hold
  about 2.8 GB.

## Validation that decides done

These items are essential. They are here for reference.

- A real model end to end, after 2026-11-24 08:00 UTC, one run at a time. Then the bench against the reference
  server.
- OpenAI is not run.
