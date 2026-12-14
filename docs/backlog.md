# Backlog: work that is not essential

This list holds the work that the Zig ymir does not need to be usable. Each item names its size (S, M, L)
and the decision or the default that is on file. Do these items with the Zig ymir itself.

Last update: 2026-12-14.

## User interface

- **GUI role sizes** (S). The sizes are fixed.
- **Diff toolbar ink check** (S, not a release blocker). `diff-size-changes-ink-px` at 1×
  expects 56×14 but measures 56×13 on Mocha. At 2× it measures the expected 111×26.
  The top of `h` has identical mask and atlas bytes (118 → 127) in both renderers. On the
  reference GPU, changing only the palette moves that pixel below the RGB midpoint. The
  candidate 1× pixel at (1402,74) and the 2× pixel at (1743,161) have the same ink, ground
  and final RGB (114,118,139). Counting both recovers the top row but widens the 2× label
  to 112 pixels. Keep the original check and records. A future fix needs pre-blend coverage
  or an equivalent measurement, not a looser RGB cutoff.
- **Real-terminal checks**. Test kitty (OSC 66, mode 2027, Shift+Enter) and Ctrl+Z in a real shell.
- **A person looks at the GUI**. Run `zig build visual_review` to generate the themes, tofu,
  shapes, role-size, diff-ink (1×/2×), and `--font-scale` PNGs under `zig-out/visual-review/`.

## Server

- **Histogram diff** (M). It gives more readable patches. It is slower on typical edits in ReleaseFast, so
  Myers stays. The branch `ymir/yw_9114bfcadd91cf24` keeps the work.
- **Codex CLI as a backend** (M, implemented; policy review passed 2026-12-14). `codex/<model>`
  runs through `codex app-server --stdio --strict-config` with `agents.enabled=false`,
  `features.multi_agent=false`, `features.multi_agent_v2=false`, native
  shell/apps/hooks/plugins/web-search disabled, `approvalsReviewer=user`, fail-closed
  `mcpServerStatus/list`, `-32601` unknown-request rejection, and `OPENAI_*`/`CODEX_*` env
  stripping (`docs/design/codex-backend.md`, 70 codex tests passing).
- **`worker_quota_confirm`** (L). The default is A: leave it as it is.
- **Masking on the Claude child** (M). The default is A: do as the reference server does. Option B: hide the
  granted secret files from the Claude sandbox, and add `Read(//path)` deny entries.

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

- **AST rule impact measurement** (S, measured 2026-12-14). Paired A/B/C `ReleaseFast`
  benchmarks are recorded in `docs/metrics/ast-rules-bench.md` (269 Zig files: 6 ms / 4.5 s /
  8.0 s median for 0 / 3 / 9 rules; 5-file changed set: 5 ms / 12 ms / 26 ms median). Safe for
  changed-file `check{}` checks; keep full-repo `ast_lint` sweeps scoped or parallelized first.
- **`zig-pkg` per worktree** (S). The default is B: leave it as it is. Each worktree fetches about 260 MB.

## Validation that decides done

These items are essential. They are here for reference.

- A real model end to end, after 2026-11-24 08:00 UTC, one run at a time. Then the bench against the reference
  server.
- OpenAI is not run.
