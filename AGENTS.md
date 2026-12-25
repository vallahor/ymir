# AGENTS.md
Operational rules, review policy, gate workflows, and cache management: [docs/development.md](docs/development.md).
## Index
- `server/`: `ymir-server` (host and runners). The wire is the sole external contract.
- `ui/client/` and `ui/ymui/`: shared wire client, UI core, Levi layout (L2), and Titan design
  system (L3) (no SDL or GPU dependency); they talk to the server only through the wire.
- `ui/tui/`, `ui/app/`, and `ui/gui/`: terminal UI (`ymir`) and desktop GUI (`ymir-gui`)
  frontends. Selectable with `-Dui=none|tui|gui|both` (default `tui`).
- `tools/`: native Zig programs built and run via `build.zig` (move touched `tools/*.lua` to Zig).
- `docs/architecture/primitives.zon`: primitives, ownership roots, invariants, and review/skill
  traits (`zig build doc_check`; `zig build primitives_classify -- <path>...`).
- `docs/titan/`: UI layers L0-L5, Levi, design systems, routes, testing, and the generated API
  index and component registry (`zig build titan_index`; `doc_check` fails when they are stale).
- `docs/architecture/model-text.md`: result formats a model reads (fx2/TOON); cite it before changing any output.
- `docs/development.md`, `docs/workflows.md`, `docs/codemode-fine-tuning.md` & `.ymir/workflows/`: coding, review, gate, declarative `.zon` workflow authoring/conversion (`skill{load="workflow-authoring"}`), and fine-tuning orchestration.
- `docs/testing.md`: testing policy, capability placement, contract tests, and test hygiene.
- `docs/gate.md`: `zig build gate`, `zig build run -- gui|tui|server`, and `zig-out/bin/` layout.
- `docs/lessons/decisions/`: recorded user decisions (read titles and cite before picking a
  backend, default, or wording; also query `lessons{}`).

## Always-on rules
- **Skills:** load `zig-lang` before writing Zig; load `titan` and `ymir-ui` (plus any active UI/UX
  and QA skills in the user's session) on UI tasks; load `engineering-checks` for lanes and gates.
- **No personal or absolute paths:** never put absolute or machine-specific paths in tracked files.
- **Critical reviews:** use `claude-subscription/claude-fable-5-2` at high effort, including supervision.
- **Zig only:** all project code and build/check/release/bench/gate steps are native Zig in `build.zig` or `tools/`, never Lua or sh (user decision 2026-12-02, lesson 168).
- **Single Zig Lua evaluator & codemode contracts:** codemode, scripts, and plugins share one native Zig Lua 5.4 VM; no C Lua VM, `@embedFile` Lua preludes, `require`, or FFI. Never write `tostring()` in prompts, examples, scripts, or new/edited Lua test snippets (lesson 414). Preserve closed-world `->{...}` contracts (correctness > speed > tokens, no bloat cap, lesson 426), method-call-only `:` helpers (no list metatable), `try(expr)`, and sync `.agents/skills/codemode-style/SKILL.md` on contract changes; never use `gemini-4-carbon` in tests/audits (lesson 427).
- **Code features are generic; language-specific config lives outside source code in dynamic `.zon` files** (user decisions 2026-12-23, 2026-12-24): a codemode or search feature that reads code (`symbols{}`, `grep{}` columns, `into=`, `test_block`, import resolution) works generically for every language through tree-sitter nodes and shared schema-driven mechanisms — never per-language branches, per-language files, hand lexers, or hardcoded per-language tables in `.zig` source code. Anything specific to a language, project, or tool behavior MUST live outside `.zig` source code in `.zon` config files (embedded default + dynamic runtime load/override from `~/.ymir/` and `<repo>/.ymir/` via `std.zon.parse.fromSlice`), so it can be changed or extended without recompiling. A form that a language does not have is told in the result, never a wrong row or an error. With no installed grammar, `grep{}` gives approximate rows, marked as not proved (backlog #1584).
- **Closed sets are enums:** store and pass Zig enums inside the server and compare with `switch`,
  not `std.mem.eql`; convert strings only at edges (`std.meta.stringToEnum` / `StaticStringMap`), rejecting unknown values as errors.
- **Style and commits:** `snake_case` functions/variables (`host_conn`, `turn_loop`), `PascalCase`
  types, `SCREAMING_SNAKE_CASE` constants; ASD-STE100 commit messages; describe code in its own
  terms, never as a copy or translation of another project.
- **Decisions:** never file a default route or recorded user decision as "not essential" or "backlog".
- **Live binaries and UI flows:** never overwrite the user's running or installed binaries or kill
  an active host directly from an unverified commit. Build into `zig-out/bin/` (`zig build` or
  `zig build run -- gui|tui|server`) and verify real interactive GUI flows (e.g.
  `YMIR_HEADLESS_REAL=1 ./zig-out/bin/ymir-gui --headless ...`) before handing off UI/host changes.
- **Worktrees:** never run `git worktree add` or make a checkout in `/tmp` by hand (user decision 2026-12-22). Small change: directly in `main`. Larger or parallel change: `workflow.start{name="lane", args={task="..."}}` (or `code=`), so that ymir owns the worktree. Choose before the first edit; clean up after the merge without a request ([docs/development.md](docs/development.md#worktrees-and-the-zig-cache)).
## Fast verification path
- **Do not over-test** (user decision 2026-12-22): while you implement, run only `zig build check` (`check{}`), never tests between edits. When the implementation is complete, run the affected tests once, correct all failures together, then run only the failed tests again. Full suite: once, at the merge into `main`.
- Server-only: `zig build check -Dui=none`; client-only: `zig build check_clients`. **Build mode** (user decision 2026-12-22): Debug for builds and tests; `-Doptimize=ReleaseFast` only when the user asks for it (user decision 2026-12-23), also for a bench or a frame or open time.
- Fast inner-loop tests: prefer `test_server_lua|foundation|providers|syntax` (~12–25 s) or
  `test_server_unit` (`-Dfixtures=false`) with runtime `-Dfilter=...` (~1 s switch); default `test`
  and `test_server` run 4 parallel shards (`-Dshards=N`). Keep leaf roots acyclic, never pass
  `.filters` to `b.addTest`, and avoid hot Debug-allocator loops or unconfigurable multi-second waits ([docs/testing.md](docs/testing.md)).
- Tests default to `"No new tests needed"` unless protecting silent-break invariants or regressions.
- Before `done{}` (once after final edit): `zig build check`, narrow `-Dfilter` tests from `zig build verify_table -Dbase=<base>` (skip for docs/copy), `zig build diff_lint -Dbase=<base>`, `zig fmt`, `zig-lang` handoff items 3, 5-9. Full gate/handoff: [docs/development.md](docs/development.md).
## Backlog
Project-wide work items, bugs, and follow-ups live in `planner.db` (`backlog` table), never only in chat memory:
- **Add:** `backlog{add="[area] concise summary", kind="task"}` (or `kind="question"`).
- **Close / block:** `backlog{id=N, done="commit or summary"}` / `backlog{id=N, blocked="reason"}`.
- **Filter with `db{}`:** `db{from="backlog"}:where{state="open"}` or narrow by tag/text
  with `db{from="backlog"}:where{state="open", text={contains="[ui]"}}` (columns:
  `id, kind, state, run, text, decision, updated`; `from="requests"` scopes to the session tree).
