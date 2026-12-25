# Development guide

This guide holds the operational rules for coding, handoff, review, builds, gates, and worktree
caches. See [AGENTS.md](../AGENTS.md) for the always-on pointer index,
[docs/testing.md](testing.md) for testing policy, [docs/gate.md](gate.md) for gate and
preview build internals, and [docs/codemode-fine-tuning.md](codemode-fine-tuning.md) plus
[`.ymir/workflows/codemode_fine_tuning.zon`](../.ymir/workflows/codemode_fine_tuning.zon) for
orchestrated multi-model codemode prompt and helper fine-tuning.

## Coding rules

### Naming and prose

- Use `snake_case` for functions and variables, `PascalCase` for types, and `SCREAMING_SNAKE_CASE`
  for constants. Compound words take `_` (`host_conn`, `turn_loop`).
- Write what the code does and why, in its own terms. Do not describe code as a copy, rewrite, or
  translation of another project. When an outside reference is needed (license, algorithm, or
  specification), place it in a comment stating where it comes from and why.
- Commit messages use ASD-STE100 (Simplified Technical English): short sentences, active verbs, and
  one topic per sentence.

### Skills and critical reviews

- Load the `zig-lang` skill (`.agents/skills/zig-lang/SKILL.md`; the global skill folder links to
  it) before writing Zig.
- Load `engineering-checks` for lane coordination, integration, extraction, tests, and gates.
- Use `claude-subscription/claude-fable-5-2` at high effort for critical reviews, including supervision.
- Consult the main checkout's `docs/lessons/decisions/` and `lessons{}` for recorded user choices
  before picking a backend, default, or wording.

### Zig-only tooling and single Lua evaluator

- All project code is Zig, never Lua or sh. Build, release, packaging, checks, smoke runs,
  benchmarks, and conformance are `build.zig` steps or small Zig programs in `tools/` that
  `build.zig` builds for the host and runs (`b.addExecutable` + `b.addRunArtifact`). A fresh
  machine with Zig and no installed ymir runs every step with `zig build <step>` on macOS, Linux,
  and Windows. Do not run a Lua script from a build step. When you touch an old `tools/*.lua`,
  move it to Zig (user decision 2026-12-02, lesson 168).
- Lua in this repository is only test or benchmark data (inputs of codemode tests) and the user
  extension path. Server behavior, codemode helpers, preludes, built-in tools, and built-in
  plugins are native Zig, never embedded Lua (no `@embedFile` of a Lua prelude).
- Lua is the main user extension path on one shared native Zig evaluator covering codemode, user
  scripts, and Lua plugins. User plugins call the harness, codemode, and other features through
  Zig functions bound into the evaluator; a small Lua connector file is allowed only when a plugin
  need has no other way. Never add a C Lua VM, or `io`, `os`, `require`, or FFI for plugins: a
  plugin's only effects are harness API calls through the policy check.
- **No `tostring()` in codemode:** never write `tostring()` in codemode prompts, examples, helper
  docs, scripts, or new/edited Lua test snippets (except tests specifically verifying VM `tostring`
  compatibility). Return tables directly for TOON rendering or inspect fields directly so scripts
  stay simple for models (user decision 2026-12-16, lesson 414).
- **Codemode contracts & anti-regression ([docs/codemode-fine-tuning.md](codemode-fine-tuning.md), run via `workflow.start{name="codemode_fine_tuning", ...}`):**
  - Priority order is **CORRECTNESS > SPEED > TOKENS** with no arbitrary prompt bloat cap
    (lessons 409, 426). Keep closed-world signatures, finite enums, and return fields (`->{...}`)
    inline; move only cold topics to `help{load="..."}`.
  - Keep `:` data-helper dispatch method-call-only (`OP_SELF`, raw fields win, no list metatable)
    and keep `try(expr)` preserving parallel `read`/`grep` batches.
  - Prefer a Zig VM/runtime fix over a prompt warning when models hit the same trap; update
    `.agents/skills/codemode-style/SKILL.md` and `contract_parity_test.zig` in the same commit
    whenever a codemode contract changes. Never use `gemini-4-carbon` in probes/audits (lesson 427).

### Closed sets are enums

A string with a closed set of values (kinds, states, modes, decisions, method names, error kinds,
tool names, setting keys) is a Zig enum inside the server. Pass and store the enum; compare with
`switch`, never `std.mem.eql`.

- Convert from a string only where data enters (wire decode, settings parse, db read, script call)
  with one table lookup (`std.meta.stringToEnum` or a comptime `std.StaticStringMap`).
- Convert to a string only where data leaves (wire encode, db write, display).
- Reject an unknown string at the edge as an error value instead of storing raw text.

```zig
const Mode = enum { ask, allow, deny };

fn parse_mode(raw: []const u8) error{InvalidMode}!Mode {
    return std.meta.stringToEnum(Mode, raw) orelse error.InvalidMode;
}
```

## Handoff and review

### Lane scope and pre-handoff checks

A lane delivers one topic in 25 to 60 turns from merged `main`. Before calling `done{}`, with
`<base>` set to the merged `main` commit, run and report every applicable item **once** after the
final edit (never run test suites between intermediate edits):

1. `zig build check` (iterate with `zig build check` / `check{}` only while editing)
2. `zig build verify_table -Dbase=<base>` and the narrow `-Dfilter` tests it names (skip test runs
   when only docs, comments, or copy changed; `"No new tests needed"` is the default per
   [docs/testing.md](testing.md))
3. `zig build diff_lint -Dbase=<base>` (fails on lines over 100 bytes and `catch {}`; fix each
   review hit or name it with the reason)
4. `zig fmt` on all changed Zig files
5. Items 3 and 5 to 9 of the "Before handoff" list in `.agents/skills/zig-lang/SKILL.md` audited
   against `git diff <base>...HEAD`

A lane does not run the whole test suite, repeated test loops, or other gate steps.
### Integration vs background gate

The integrator merges a lane into `main` after fast checks in the warm integration clone
(`zig build check`, `zig fmt --check`, and the `-Dfilter` tests of the merged areas). The
full gate does not hold the merge (user decision 2026-12-03,
[main-merges-on-fast-checks-gate-runs-after.md](lessons/decisions/main-merges-on-fast-checks-gate-runs-after.md)).

### Baseline tests and contracts

- Port parity checks ended (user decision 2026-12-03,
  [port-parity-checks-end.md](lessons/decisions/port-parity-checks-end.md)). The Zig tests are the
  baseline: no parity runs, no reference ledger, no probes against an earlier reference binary,
  and no `reference:` marker is needed on a new test. Existing regression tests stay as regression
  tests.
- Model-visible contracts vs copy: keep tests on active refusal contracts, wire schemas, and
  observable behavior. A change to an active refusal or wire contract is deliberate: update its
  test in the same commit and name it in the report. Do not add byte-for-byte pins of
  instructional prompts or descriptions, or tautological absence tests for vanished copy (see
  [docs/testing.md](testing.md)).
- Testing bar ([docs/testing.md](testing.md)): "No new tests needed" is normal when existing tests
  already run the changed path, or for copy, layout, docs, config, or behavior-preserving
  refactors. Add a test for critical denials or invariants, bug fixes (one red-then-green
  regression test), or new observable behavior not yet covered. Extend the capability's existing
  test instead of creating a new slice-numbered block, and never add invasive test-only code to
  production.
- A measurement is needed only for a speed claim. Before a speed lane, measure the route, then
  change it.
- Delegated code changes require an independent review before merging; critical policy, sandbox, and trust reviews run on claude-subscription/claude-fable-5-2 at high effort.

### Review blockers, rework, and decisions

- A review blocks only on:
  - an acceptance criterion of the brief that fails;
  - a model-visible text that changed without a reason (cite the input and both outputs);
  - a policy failure (a denied read, write, or run takes effect, or its data appears in a result);
  - a regression against `main` (lost data, a weaker check, or a weaker test).
  Every other finding is a note with an owner and does not hold the merge.
- A review after a rework reads only the listed blockers and the rework commits; it does not audit
  the whole lane again.
- New work starts a new worker with a narrow brief (one topic, about 150 turns), not a resume of a
  long lane.
- Before writing a brief or ruling that picks a backend, default, or wording, read the titles in
  `docs/lessons/decisions/` and cite the decision.
- An item that is a default route or a recorded user decision is never filed as "not essential" or
  "backlog".

## Build, test, and gate

- While iterating: `zig build check` (type check without linking a binary; fastest), or
  `zig build` when you need the binaries in `zig-out/bin/`. Debug is the default mode because it
  compiles fastest.
- Server-only edits iterate with `zig build check -Dui=none`; client-only edits with
  `zig build check_clients` (add `-Dui=tui` or `-Dui=gui` to narrow further).
- Build and run locally from one unified output folder (`zig-out/bin/` holds `ymir-server`,
  `ymir`, `ymir-gui`, and `libfff_c.*` side by side, matching the shipped layout):
  - `zig build run -- gui [ARGS]` installs updated binaries into `zig-out/bin/` and starts
    `zig-out/bin/ymir-gui` (reusing `.zig-cache` for unchanged targets; add `-Dui=gui` to skip
    building the TUI on a cold build, or use `zig build run_gui -- [ARGS]`).
  - `zig build run -- tui [ARGS]` runs `zig-out/bin/ymir` (or `zig build run_tui -- [ARGS]`).
  - `zig build run -- server [ARGS]` (or `zig build run -- [SERVER_FLAGS]`) runs
    `zig-out/bin/ymir-server`.
  - After a build, run `./zig-out/bin/ymir-gui`, `./zig-out/bin/ymir`, or
    `./zig-out/bin/ymir-server` directly; sibling lookup finds `ymir-server` and `libfff_c.*` in
    the same folder.
- **Never overwrite live binaries without real end-to-end verification:** never replace an
  installed release pointer or kill the user's active host/GUI from an unverified commit. Unit
  tests with fake hosts do not catch frame-loop/live-host regressions (such as flooding a real
  host with synchronous RPCs); before shipping any UI or host-link change, verify opening and
  switching real sessions on `./zig-out/bin/ymir-gui` (`YMIR_HEADLESS_REAL=1`) while keeping the
  user's previous working binary untouched until the user chooses to switch.
- When a change is done: run its tests once with `zig build test -Dfilter=NAME` (or the area step
  printed by `zig build verify_table -Dbase=<base>`).
- `zig build -Doptimize=ReleaseFast` only when the user asks for it (user decision 2026-12-23), also
  for benchmarks and profiling. Report a speed measured in Debug as a Debug measurement.
- Gate builds ([docs/gate.md](gate.md)):
  - `zig build gate -- REV` runs the gate in a clean clone and writes `.ymir/local/runs/gate-SHA/`.
- Background gate lifecycle: the gate runs after merge on the `main` tip in the background. A tip
  that passes receives the tag `green/<sha>`. A gate failure gets a fix lane immediately while
  other lanes continue.
- Gate steps are defined by the step table of `tools/gate/gate.zig` (`disk`, `fetch`, `fmt`,
  `test`, `conformance`, `doc_check`). The gate gives each run its own `HOME` and `TMPDIR`
  outside any git repository so `rg`, `fff`, and marker searches cannot see this checkout's
  `.gitignore` or files. Run gate steps through `zig build gate`, not by hand, and verify test
  counts and zero leaks in the test log.
- Build slot budget: verify at least 13 GiB free disk space and a local cache below 976562 KiB
  (`zig build disk`; run first by the gate).
- Release configuration for benches, probes, and gates: the `fff` library present
  (`YMIR_FFF_LIB`), `rg` on `PATH`, and default settings. Each search row must name the backend
  that answered (`details.search`); a row without it is void.
- Skipped tests: every skipped test must be listed with its reason. A test that skips due to a
  missing component (library, tool, or environment variable) is a gap of the gate, not a pass:
  provide the component to the gate.

## Worktrees and the Zig cache

- Never run `git worktree add` or make a checkout in `/tmp` by hand (user decision 2026-12-22).
  Make a small change directly in the main checkout. For a larger or parallel change use
  `workflow.start{name="lane", args={task="..."}}` (or `code=`), so that ymir owns the worktree.
- Choose the place before the first edit and do not move the work later. Uncommitted work of
  another session in `main` is not a reason for a worktree: leave those files alone, or ask the user.
- After the merge, run `workflow.cleanup{ids={...}}` and delete your temporary folders and Zig
  caches. Do not wait for the user to ask.
- Each worktree maintains its own `.zig-cache/`, `zig-out/`, and `zig-pkg/` (ignored by git,
  hundreds of MB). ymir holds worktree cleanup while those directories remain: after merging the
  branch, copy any uncommitted work you want to keep, delete those directories in the background
  (`rm` can take minutes), and run cleanup again.
- Never run `zig fetch <url>` against the shared global cache; populate `zig-pkg/` with
  `zig build --configure` (or `zig build --fetch` to include lazy deps).
- For clean builds, private caches, the "hash mismatch" repair, and clean-fetch builds, see
  section 3 of [build-test.md](../.agents/skills/zig-lang/references/build-test.md).
