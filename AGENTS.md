# AGENTS.md

Detailed operational rules, review policy, gate workflows, and cache management live in
[docs/development.md](docs/development.md).

## Index

- `server/`: `ymir-server` (host and runners). The wire is the sole external contract.
- `ui/client/` and `ui/ymui/`: shared wire client and Clay layout/component modules (no SDL or
  GPU dependency); they talk to the server only through the wire.
- `ui/tui/`, `ui/app/`, and `ui/gui/`: terminal UI (`ymir`) and desktop GUI (`ymir-gui`)
  frontends. Selectable with `-Dui=none|tui|gui|both` (default `both`).
- `tools/`: native Zig programs built and run via `build.zig` (move touched `tools/*.lua` to Zig).
- `docs/architecture/primitives.zon`: primitives, ownership roots, invariants, and review/skill
  traits (`zig build doc_check`; `zig build primitives_classify -- <path>...`).
- `docs/architecture/model-text.md`: result formats a model reads (fx2/TOON); cite it before changing any output.
- `docs/development.md`: full coding, handoff, review, build, gate, and worktree/cache reference.
- `docs/testing.md`: testing policy, capability placement, contract tests, and test hygiene.
- `docs/gate.md`: `zig build gate`, `zig build run -- gui|tui|server`, and `zig-out/bin/` layout.
- `docs/lessons/decisions/`: recorded user decisions (read titles and cite before picking a
  backend, default, or wording; also query `lessons{}`).

## Always-on rules

- **Skills:** load `zig-lang` (`.agents/skills/zig-lang/SKILL.md`) before writing Zig; load
  `engineering-checks` for lane coordination, integration, extraction, tests, and gates.
- **Critical reviews:** use `claude-subscription/claude-fable-5-2` at high effort, including supervision.
- **Zig only:** all project code and build/check/release/bench/gate steps are native Zig in
  `build.zig` or `tools/`, never Lua or sh (user decision 2026-12-02, lesson 168).
- **Single Zig Lua evaluator:** codemode, user scripts, and user plugins share one native Zig Lua
  5.4 VM; no C Lua VM, no `@embedFile` Lua preludes, and no `io`, `os`, `require`, or FFI.
- **Closed sets are enums:** store and pass Zig enums inside the server and compare with `switch`,
  not `std.mem.eql`; convert strings only at edges (`std.meta.stringToEnum` / `StaticStringMap`),
  rejecting unknown values as errors.
- **Style and commits:** `snake_case` functions/variables (`host_conn`, `turn_loop`), `PascalCase`
  types, `SCREAMING_SNAKE_CASE` constants; ASD-STE100 commit messages; describe code in its own
  terms, never as a copy or translation of another project.
- **Decisions:** never file a default route or recorded user decision as "not essential" or
  "backlog".
- **Live binaries and UI flows:** never overwrite the user's running or installed binaries or kill
  an active host directly from an unverified commit. Build into `zig-out/bin/` (`zig build` or
  `zig build run -- gui|tui|server`) and verify real interactive GUI flows (e.g.
  `YMIR_HEADLESS_REAL=1 ./zig-out/bin/ymir-gui --headless ...`) before handing off UI/host changes.
## Fast verification path

- While iterating: `zig build check` (Debug default; `-Doptimize=ReleaseFast` only for benches).
- Server-only edits iterate with `zig build check -Dui=none`; client-only edits with `zig build check_clients`.
- Before `done{}` (with `<base>` merged main): run `zig build check`,
  `zig build verify_table -Dbase=<base>` plus the named `-Dfilter` tests,
  `zig build diff_lint -Dbase=<base>`, `zig fmt` on changed files, and items 3 and 5-9 of
  `zig-lang` "Before handoff".
- Full handoff, review blockers, background gate (`green/<sha>`), and cache/worktree cleanup:
  [docs/development.md](docs/development.md) and [docs/testing.md](docs/testing.md).
