# AGENTS.md

## Layout

- `server/`: `ymir-server`, the server (host and runners). The one external contract is the wire.
- `ui/gui/` and `ui/tui/`: clients. They talk to the server only through the wire.
- `tools/`: project programs in Zig that `build.zig` builds and runs. The `tools/*.lua` files there are old scripts
  that move to Zig; do not add new ones.
- `docs/architecture/primitives.zon`: system primitives, ownership roots, invariants, doc links, and review/skill
  traits (validated by `zig build doc_check`; classify paths with `zig build primitives_classify -- <path>...`).
- `docs/testing.md`: testing policy (when a change needs a test, capability-based placement, workflow tests with
  independent oracles, no copy pins or tautological absence tests, and no invasive test-only code in production).

## Rules

- Zig: load the `zig-lang` skill (`.agents/skills/zig-lang/SKILL.md`; the global skill folder links to it) before you write Zig.
- Load `ymir-ui` only for changes to drawn GUI pixels or TUI cells, including captures.
- Load `engineering-checks` for lane coordination, integration, extraction, tests and gates.
- Use `openai-chatgpt/gpt-6.2-astra` at high effort for critical reviews, including supervision.
- Use the main checkout's `docs/lessons/decisions/` and `lessons{}` for recorded user choices.
- For app drawing, read `a0301b53d` by object ID in the Odin checkout `/Users/vallahor/projects/odin/ymir`.
- Kit states: `longbridge/gpui-kit@59d2accb`; `.ymir/local/runs/yw_88e22042139d1b59/kit-spec.md`.
- Names: `snake_case` for functions and variables, `PascalCase` for types, `SCREAMING_SNAKE_CASE` for constants;
  compound words take `_` (`host_conn`, `turn_loop`).
- Write what the code does and why, in its own terms. Do not call code a port, a translation or a copy of another
  project. A needed outside reference (licence, algorithm, specification) goes in a comment that says where it comes
  from and why.
- All project code is Zig, never Lua or sh. Zig has a build system: build, release, packaging, checks, smoke runs,
  benches and conformance are `build.zig` steps, or small Zig programs in `tools/` that `build.zig` builds for the
  host and runs (`b.addExecutable` + `b.addRunArtifact`). A fresh machine with Zig and no installed ymir runs every
  step with `zig build <step>` on macOS, Linux and Windows. Do not run a Lua script from a build step. When you touch
  an old `tools/*.lua`, move it to Zig (user decision 2026-12-02, lesson 168).
- Lua in this repo is only test or bench data (inputs of codemode tests) and the user extension path below.
  Server behavior, codemode helpers, preludes, built-in tools and built-in plugins are native Zig, never embedded
  Lua (no `@embedFile` of a Lua prelude). Lua plugins are written by users; the
  server loads them on the one evaluator. Plugins call the harness, codemode and other features through Zig functions
  bound into the evaluator; a Lua connector file is allowed only when a plugin need has no other way, and it stays
  small.
- Lua is the main extension path. One evaluator: codemode, user scripts and Lua plugins. Never add a C Lua VM, or `io`,
  `os`, `require` or FFI for plugins: a plugin's only effects are harness API calls through the policy check.
- Closed sets are enums: a string with a closed set of values (kinds, states, modes, decisions, method names, error
  kinds, tool names, setting keys) is an enum inside the server. Pass and store the enum; compare with `switch`, not
  `std.mem.eql`. Convert from a string only where it enters (wire decode, settings parse, db read, script call) with one
  table lookup (`std.meta.stringToEnum` or a comptime `StaticStringMap`), and to a string only where it leaves (wire
  encode, db write, display). An unknown string at the edge is an error value, not a stored string.
- Commit messages use ASD-STE100 (Simplified Technical English): short sentences, active verbs, one topic per
  sentence.

## Handoff and review

- A lane delivers one topic in 25 to 60 turns, from the merged main. Before `done{}`, with `<base>` the merged
  main: `zig build check`; `zig build verify_table -Dbase=<base>` and the tests it names (the filters of the
  changed areas and each contract test); `zig build diff_lint -Dbase=<base>` (it fails on a long line and on
  `catch {}`; fix each review hit or name it with the reason); `zig fmt` on its changed files; and items 3 and
  5 to 9 of the "Before handoff" list of the `zig-lang` skill on `git diff <base>...HEAD`. Report each item. A
  lane does not run the whole suite or other gate steps. The integrator merges a lane into main after the fast
  checks in the warm integration clone (`zig build check -Dgui`, `zig fmt --check`, the `-Dfilter` tests of the
  merged areas); the gate does not hold the merge (user decision 2026-12-03,
  `main-merges-on-fast-checks-gate-runs-after.md`).
- The port from the Odin reference is done (user decision 2026-12-03, `port-parity-checks-end.md`). The Zig
  tests are the baseline: no parity runs, no reference ledger, no probes against the reference binary, and no
  `reference:` marker is needed on a new test. The tests that came from the reference stay as regression tests.
- Model-visible contracts vs copy: keep tests on active refusal contracts, wire schemas, and observable behavior.
  A change to an active refusal or wire contract is deliberate: update its test in the same commit and name it in
  the report. Do not add byte-for-byte pins of instructional prompts/descriptions or tautological absence tests for
  vanished copy (see `docs/testing.md`).
- Testing bar (`docs/testing.md`): "No new tests needed" is normal when existing tests already run the changed path
  or for copy, layout, docs, config, or behavior-preserving refactors. Add a test for critical denials/invariants,
  bug fixes (one red-then-green regression test), or new observable behavior not yet covered; extend the capability's
  existing test instead of creating a new slice-numbered block, and never add invasive test-only code to production.
  A measurement is needed only for a speed claim. Only policy, sandbox and trust changes get an independent review.
- Before a speed lane: measure the route, then change it.
- A review blocks only on: an acceptance criterion of the brief that fails; a model-visible text that changed
  without a reason (with the input and both outputs); a policy failure (a denied read, write or run takes effect, or its data shows in a
  result); or a regression against main (lost data, a weaker check, a weaker test). Every other finding is a note
  with an owner, and it does not hold the merge.
- A review after a rework reads the listed blockers and the rework commits only. It does not audit the lane again.
- New work is a new worker with a narrow brief (one topic, about 150 turns), not a resume of a long lane.
- Before a brief or a ruling that picks a backend, a default or a text: read the titles in
  `docs/lessons/decisions/` and cite the decision.
- An item that is a default route or a recorded user decision is never filed as "not essential" or "backlog".

## Build and test

- While you work: `zig build check` (type check, no binary: the fastest), or `zig build` when you need the binary.
  Debug is the default mode because it compiles fastest.
- When a change is done: its tests once, `zig build test -Dfilter=NAME`. `zig build verify_table -Dbase=<base>`
  prints the names.
- Benchmarks and profiling only: `zig build -Doptimize=ReleaseFast`. A speed claim needs a ReleaseFast measurement.
- `zig build gate -- REV` runs the gate steps below in a clone and writes `.ymir/local/runs/gate-SHA/`;
  `zig build preview` makes a ReleaseFast GUI build of HEAD ([docs/gate.md](docs/gate.md)).
- The gate runs after the merge, on the main tip, in the background. A tip that passes gets the tag
  `green/<sha>`; preview builds and restarts use the last green tip only. A gate failure gets a fix lane at
  once, and the other lanes go on.
- The gate steps and their commands are the step table of `tools/gate/gate.zig` (fetch, fmt, test, conformance,
  doc_check, headless). The gate gives a run its own HOME and TMPDIR outside any git repository: a path inside
  this checkout lets rg, fff and marker searches see its `.gitignore` and files. Run the steps through
  `zig build gate`, not by hand. In its test log, check the GUI test counts and zero leaks.
- In the build slot, check for at least 13 GiB free and a local cache below 976562 KiB.
- A bench, a probe and the gate run the configuration that the release ships: the fff library present
  (`YMIR_FFF_LIB`), `rg` on `PATH`, the default settings. Each search row names the backend that answered
  (`details.search`); a row without it is void.
- A skipped test is listed with its reason. A test that skips for a missing component (a library, a tool, a
  variable) is a gap of the gate, not a pass: give the gate the component.

## Worktrees and the Zig cache

- Each worktree has its own `.zig-cache/`, `zig-out/` and `zig-pkg/` (ignored by git, hundreds of MB). ymir holds
  a worktree cleanup while they remain: after the branch is merged, delete them in the background (`rm` can take
  minutes), then run the cleanup again. Copy any uncommitted work you want to keep first.
- Never run `zig fetch <url>` with the shared global cache; fill `zig-pkg/` with `zig build --fetch`.
- Clean builds, private caches, the "hash mismatch" repair and the clean-fetch build: section 3 of
  `.agents/skills/zig-lang/references/build-test.md`.
