# AGENTS.md

## Layout

- `server/`: `ymir-server`, the server (host and runners). The one external contract is the wire.
- `ui/gui/` and `ui/tui/`: clients (not started yet). They talk to the server only through the wire.
- `tools/`: project programs in Zig that `build.zig` builds and runs. The `tools/*.lua` files there are old scripts
  that move to Zig; do not add new ones.

## Rules

- Zig: load the `zig-lang` skill (`.agents/skills/zig-lang/SKILL.md`; the global skill folder links to it) before you write Zig.
- Load `ymir-ui` only for changes to drawn GUI pixels or TUI cells, including captures.
- Load `engineering-checks` for lane coordination, integration, extraction, tests and gates.
- Use `openai-chatgpt/gpt-6.2-astra` at high effort for critical reviews, including supervision.
- Use the main checkout's `docs/lessons/decisions/` and `lessons{}` for recorded user choices.
- Save failed gate output under `.ymir/local/runs/` before scratch cleanup.
- Ask the catalog owner to link a new skill and restart the server if load by name fails.
- For app drawing, read `a0301b53d` by object ID; see `docs/parity/codemode-harness-policy.md:162`.
- Kit states: `longbridge/gpui-kit@59d2accb`; `.ymir/local/runs/yw_88e22042139d1b59/kit-spec.md`.
- Keep `docs/parity/visual` unchanged.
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

- A lane delivers one topic in 25 to 60 turns, from the merged main. Before `done{}`: `zig build check`, the
  `-Dfilter` tests of the areas it touched, `zig fmt` on its changed files, and the "Before handoff" list of
  the `zig-lang` skill on `git diff <base>...HEAD`. Report each item of the list. A lane does not run the whole
  suite or other gate steps. The integrator merges a lane into main after the fast checks in the warm
  integration clone (`zig build check -Dgui`, `zig fmt --check`, the `-Dfilter` tests of the merged areas);
  the gate does not hold the merge (user decision 2026-12-03, `main-merges-on-fast-checks-gate-runs-after.md`).
- Model-visible text: take each refusal text and the order of the argument checks from the reference lines. Compare
  the refusal and error paths with both binaries, not only the normal case.
- Tests of ported behavior: write the reference test itself as a Zig test, with the same fixture and the same expected
  strings byte for byte, and a comment `reference: <file>:<line>` (the file at `a0301b53d`). Write it before the fix. A
  test with an input that the real binary never produces, or with a similar string, proves nothing. Never change an
  expected string of a reference test to make it pass.
- A test without a reference line needs `no reference test: <the search that showed it>`, and then the proof is the
  output of both binaries.
- The integrator runs `zig build reference_tests -- <base>` in the gate and reports the ledger counts (missing,
  differs) before and after.
- A lane is accepted when its reference test went red, then green, and, for a model-visible row whose test does
  not run the real route, one probe gives the same output on the reference binary and on the lane's build. A
  measurement is needed only for a speed claim. Only policy, sandbox and trust changes get an independent
  review; a review does not ask for more than the reference does.
- Before a speed lane: write how the reference runs the route (file and lines), then measure, then change.
- A review blocks only on: an acceptance criterion of the brief that fails; a model-visible byte that differs (with
  the input and both outputs); a policy failure (a denied read, write or run takes effect, or its data shows in a
  result); or a regression against main (lost data, a weaker check, a weaker test). Every other finding is a note
  with an owner, and it does not hold the merge.
- A review after a rework reads the listed blockers and the rework commits only. It does not audit the lane again.
- New work is a new worker with a narrow brief (one topic, about 150 turns), not a resume of a long lane.
- Before a brief or a ruling that picks a backend, a default, a text or a difference from the reference: read the
  titles in `docs/lessons/decisions/` and cite the decision. Only the user approves a difference from the reference;
  main records it as open and does not build on it.
- An item that is a default route or a recorded user decision is never filed as "not essential" or "backlog".

## Build and test

- Run the `zig build` steps from the repo root: `build.zig` is there, not in `server/`.
- While you work: `zig build check` (type check, no binary: the fastest), or `zig build` when you need the binary.
  Debug is the default mode because it compiles fastest.
- When a change is done: its tests once, `zig build test -Dfilter=NAME`.
- Benchmarks and profiling only: `zig build -Doptimize=ReleaseFast`. A speed claim needs a ReleaseFast measurement.
- `zig build gate -- REV BASE` runs the gate steps below in a clone and writes `.ymir/local/runs/gate-SHA/`;
  `zig build preview` makes a ReleaseFast GUI build of HEAD ([docs/gate.md](docs/gate.md)).
- The gate runs after the merge, on the main tip, in the background. A tip that passes gets the tag
  `green/<sha>`; preview builds and restarts use the last green tip only. A gate failure gets a fix lane at
  once, and the other lanes go on.
- Gate step: `zig fmt --check --exclude zig-pkg .` (third-party packages).
- Gate tests: `zig build test -Dgui --summary all`; check GUI test counts and zero leaks.
- Also run `zig build conformance`, `zig build doc_check`, and the parity step below.
- Hash both `a0301b53d` binaries; match the [pins](.ymir/local/runs/parity-run-recipe.md).
- Run `zig build codemode_parity -Dparity_reference=BIN` with the recipe's adjacent `fake_provider`. It runs each
  search case on three arms (fff, rg, the walk) and needs `YMIR_FFF_LIB` and rg in `/opt/homebrew/bin`.
- The gate runs in the integration worktree with HOME and TMPDIR outside any git repository: a path inside this
  checkout lets rg, fff and marker searches see its `.gitignore` and files.
- In the build slot, check for at least 13 GiB free and a local cache below 976562 KiB.
- A bench, a probe and the gate run the configuration that the release ships: the fff library present
  (`YMIR_FFF_LIB`), `rg` on `PATH`, the default settings. Each search row names the backend that answered
  (`details.search`); a row without it is void.
- A skipped test is listed with its reason. A test that skips for a missing component (a library, a tool, a
  variable) is a gap of the gate, not a pass: give the gate the component.

## Worktrees and the Zig cache

- Each worktree gets its own `.zig-cache/` and `zig-out/` (ignored by git, often hundreds of MB). The global cache
  `~/.cache/zig` is shared by all worktrees.
- ymir holds a worktree cleanup while ignored files remain. Before cleanup (after the branch is merged), delete them
  in the background, because `rm` can take minutes: `rm -rf <worktree>/.zig-cache <worktree>/zig-out`, then run
  the cleanup again. Copy any uncommitted work you want to keep first.
- Clean build measurements use empty caches without touching the shared ones:
  `ZIG_GLOBAL_CACHE_DIR=/tmp/zc-g zig build --cache-dir /tmp/zc-l -Doptimize=ReleaseFast`.
- An empty `ZIG_GLOBAL_CACHE_DIR` or `ZIG_LOCAL_CACHE_DIR` puts the cache (`b/ h/ o/ z/ tmp/`) in the current
  folder. Set them only to a path you checked is not empty; `zig env` prints ZON, not JSON.
- Never run `zig fetch <url>` with the shared global cache (Zig 0.17.1). It stores `p/<hash>.tar.gz` with the
  archive's top folder kept, so each later worktree with an empty `zig-pkg/` unpacks it to a different hash and
  stops with "hash mismatch". To fill `zig-pkg/`, run `zig build --fetch` in the worktree. To compute a new
  package hash, use a private cache: `ZIG_GLOBAL_CACHE_DIR=<empty folder> zig fetch <url>`. If the mismatch comes,
  delete `~/.cache/zig/p/<hash>.tar.gz` (the declared hash) and fetch again.
- `zig-pkg/` is fetched again in each worktree (Ghostty with its dependencies: about 260 MB). Delete it with
  `.zig-cache/` and `zig-out/` before the cleanup.
- The clean-fetch build, as a new user builds: an export of the branch, an empty `zig-pkg/` and an empty private
  global cache, `zig build check`; then a second run with an empty `zig-pkg/` and the same cache.
- Zig never prunes its caches; deleting them is safe (the next build recompiles).
