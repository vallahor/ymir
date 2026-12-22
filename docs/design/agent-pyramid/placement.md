# Pyramid placement of the pitfalls

Lane PYR, step 2. Pitfall ids are those of [pitfalls.md](pitfalls.md).

Layers, most effort first: 1 the code base (API, types, invariants); 2 static analysis (lints,
the compiler, tests, build steps); 3 verification (what a lane runs to prove a change); 4 prose
(only what a check cannot hold); 5 human review.

Ideas used, in this project's own terms: a lesson is worth most as a type or a check and least
as a sentence; the verification steps of an area are generated from the build, not written by
hand; a test counts only after it was seen to fail; a fix covers the class, not the case.

## Placement

Cost: S is one lane of 25 to 60 turns, M is two or three lanes, L is a design lane and then
several conversion lanes. "Prose it removes" names lines of the files as they were at
`f2d0947ae`.

| Id | Layer today | Highest layer that removes it | Cost | Prose it removes |
|---|---|---|---|---|
| P1 | 4 | 3: the generated table names the filters and the contract tests (prototype B) | done here | AGENTS.md 49-51 "the areas it touched" as a judgment |
| P2 | 2, not run | 3: contract tests in the table (prototype B); then 2: a step that writes the new capture for review | S | engineering-checks 50-56 (two bullets), zig-lang H8 for captures |
| P3 | 2, not run | 3: the table lists `test_app; test_gui` for `ui/app` and `ui/ymui`; approval of an image stays at layer 5 | S | none (ymir-ui V1 to V4 stay) |
| P4 | gate only | 3: a table row that maps a changed UI file to its headless scenarios | M, measure first | none today; it stops 11 of 42 red gates |
| P5 | 2 and 4 | 2: `ui_lint` rules for removed widget names (K3) and open rows (D4); 1: separate types for a fill colour and a text colour (D6) | S each | ymir-ui K3, D4 text, D6 |
| P6 | 2, per site | 1: the shared test screen fails a frame with a duplicate id; one opt-out for the test that makes one | S | 13 assert lines |
| P7 | 4 | 2: the gate compares the skipped names with a ledger (name and reason); a new skip fails | S | AGENTS.md 96-97, zig-lang T6 |
| P8 | 2, gate only | 3: the table prints `zig build doc_check` when the diff touches `docs/` or a cited file | S | none; it stops 3 of 42 red gates |
| P9 | 4 and 5 | 1: an admission value that only the policy check makes and that each effect function takes | L, user decision | zig-lang C3, H6 |
| P10 | 4 | 1: the keychain reader and the state path resolver refuse the real target in a test build | S to M | zig-lang T5 |
| P11 | 4 | 4: stays prose and review (a scan cannot see a missing error at a limit) | - | none |
| P12 | 4 | 2: a disk check program with the two numbers, run by the gate and as a step | S | AGENTS.md 92, engineering-checks 105-107 |
| P13 | none | 3: a step that runs a named test N times | S | none |
| P14 | 4 | 1: an enum at the edge (per cluster); 2: the review hit of prototype A | M per cluster | AGENTS.md 39-43 after the clusters are gone; H4 now |
| P15 | 4 | 2: prototype A | done here | zig-lang H2 as a reading task |
| P16 | 4 | 2: prototype A for line length; a name rule later | done here | zig-lang H1 awk command |
| P17 | 4 | 2: a repository lint: tracked `*.lua` and `*.sh` against an allow list, `@embedFile` of Lua outside tests | S | AGENTS.md 7-8 second sentence, 29 "Do not run a Lua script from a build step", 33 |
| P18 | 2 for docs, 4 else | 2: the same lint reads comments and skills with the word list of `doc_check.zig:202` | S | AGENTS.md 23-24 first two sentences |
| P19 | 4 and 5 | 3: a step that runs a new test against the base tree and keeps the red log | M, user decision (cost) | zig-lang T12 method, H7 |
| P20 | step, unused | 2: the gate runs `check_windows` | S, measure first | none |
| P21 | 4 | 2, in the harness: `done{}` reports how far the lane's base is behind main | S | AGENTS.md 49 "from the merged main" as a memory task |
| P22 | 4 and harness | 2, in the harness: the lane check runs the table and the lint itself | S, user decision if a tool text changes | engineering-checks 42-43 |

## Prototype A: `zig build diff_lint -Dbase=BASE`

Files: `tools/diff_lint.zig` (11 tests), a step in `build.zig`. It reads tokens with
`std.zig.Tokenizer`, line by line, so a comment and the contents of a string give no hit.

Question 1: can these rules run on the whole tree as part of `check`? No.

| Rule (level) | `server/src` | `ui` | `tools` |
|---|---|---|---|
| lines scanned | 501241 | 286261 | 24715 |
| `line_long` (fail) | 1689 | 655 | 2 |
| `catch_empty` (fail) | 59 | 14 | 2 |
| `any_error` (review) | 3 | 4 | 1 |
| `any_type` (review) | 47 | 80 | 16 |
| `error_set_inferred` (review) | 52 | 53 | 23 |
| `text_compare` (review, outside `_test.zig`) | 595 | 144 | 110 |
| `orelse_unreachable` (review, `_test.zig` only) | 2 | 1 | 0 |

The counts are of tokens in every file of the folder; pitfalls.md used a text search outside
test files, so its numbers are lower. 2421 fail hits exist today. So the lint reads only the lines a lane adds: old code stays, new
code cannot add to the count.

Question 2: how many hits and false hits on real lane work? The range
`c6078f98c...f2d0947ae` (the last 40 merges into main, 118 commits, 39115 added Zig lines):

| Rule | Hits | True | False | Note |
|---|---|---|---|---|
| `line_long` | 27 | 27 | 0 | 16 are in test files (string literals and test names) |
| `catch_empty` | 0 | - | - | |
| `any_type`, `any_error` | 0 | - | - | |
| `error_set_inferred` | 1 | 1 | 0 | `ui/app/pages/diff/diff_view.zig:3606` |
| `text_compare` | 26 | 14 | 10 | 2 not decided |
| `orelse_unreachable` | 0 | - | - | first form: 8 hits, all false; see below |

`text_compare`, the 26 hits:
- True (14): a tool name compared with `"bash"` (`server/src/codemode/codemode.zig:763`,
  `:2972`, `:5537`, `tool_fields.zig:132`); argument keys `"dir"`, `"env"`, `"command"`
  (`codemode.zig:803`, `:807`, `:5538`, `:5540`); a kill cause as text (`helpers.zig:5652`);
  provider names (`server/src/runner/process.zig:2719`, `:2720`); a scenario name
  (`tools/gate/headless_check.zig:1884`); a decision on a drawn label
  (`ui/ymui/kit/tooltip.zig:681`, `:684`).
- False (10): text decoded at an edge (`helpers.zig:5094` an environment name,
  `steps_lane.zig:131` a template word, `git/diff_meta.zig:211` a git column,
  `harness/failure_lines.zig:46` and `:170` an output marker, `harness/files.zig:9999` a path);
  test code inside a source file (`runner/process.zig:17042`, `:17043`, `:17074`,
  `workers/lifetime.zig:1274`).
- Not decided (2): `helpers.zig:5373`, `runner/runner.zig:6816`.

Precision is 14 of 26, so `text_compare` is a review hit, not a failure. A failure needs the
type of the compared value, which a token scan does not have. Two changes came from the data:
the first form flagged 16 more compares in `_test.zig` files (fixture text; all false) and 8
`orelse unreachable` in source files (asserts of an invariant, which rule T3 does not cover).
The rule set now skips the first in test files and the second outside them.

Result on this lane's own diff (`f2d0947ae...HEAD`, 688 added Zig lines): the first run failed
with 3 long lines in the lane's own files; after the fix it gives 0 fail and 3 review hits, all
`text_compare` on edge text in `tools/diff_lint.zig` (two token texts at lines 79 and 102, one
argument at line 253).

Compile: `zig build check` exit 0; `zig build test_tools -Dfilter="diff lint"` 11 of 11 pass.

State: small and green. It can merge as it is (commits `b34eb1337`, `e37e81a03`).

## Prototype B: `zig build verify_table [-Dbase=BASE]`

Files: `tools/verify_table.zig` (5 tests), a step in `build.zig`, `path_roots` made public in
`tools/test_impact.zig`.

Question: can the per-area verification table come from the tree? Yes. For each of 11 areas
the program prints:
- the type check (`-Dgui` when the area's files feed a UI test root);
- the test steps, from the same rule table that `test_impact` uses (`path_roots`);
- the eight most frequent test name prefixes in the area's files, with counts; each is a
  valid `-Dfilter`;
- the contract tests of the area.

The contract list is the one hand-kept part: 2 filters and the 4 server areas they belong to.
The program exits 1 when a contract filter matches no test, so a renamed test cannot leave a
dead filter.

Output for two areas at `f2d0947ae` (cut to three filters):

```
## runner text: server/src/runner (866 tests)
check:     zig build check
steps:     zig build test_server;
filters:   -Dfilter="runner" (157); -Dfilter="runner process" (111); -Dfilter="runner coordination" (55);
contracts: zig build test -Dfilter="bench request: " -Dfilter="the recorded scripts give the recorded text and calls"

## ui/ymui kit: ui/ymui (652 tests)
check:     zig build check -Dgui
steps:     zig build test_app; zig build test_ymui; zig build test_gui;
filters:   -Dfilter="kit" (42); -Dfilter="elements" (28); -Dfilter="components" (24);
```

Replay on `gate-51cd2b3e` (P1, P2), by rule and not by a run: the commit changed
`server/src/runner/coordination.zig`. The table gives that path the area "runner text". Its
contract filter `bench request: ` holds 8 of the 9 tests that failed in that gate, and its
filter `runner process` holds the ninth.

Limits found:
- The whole server test root takes about 15 minutes (`docs/design/test-suite-value.md:38`), so
  a lane uses filters, not `zig build test_impact`. The table is the cheap path.
- A prefix such as `runner` also matches `runner process`. The count shows it.
- With `-Dbase` equal to HEAD every step fails at configure time with `EmptyDiff`. That is the
  existing behaviour of `tools/test_impact.zig:62` for any `-Dbase`; it is not new.
- The table has no row yet for docs, headless scenarios or Windows (plan lanes 12 and 11).

Compile: `zig build check` exit 0; `zig build test_tools -Dfilter="verify table"` 5 of 5 pass.

State: small and green. It can merge as it is (same commits).

## Not prototyped

P6, P7, P9, P10, P12, P13, P17 to P22 have a placement and a cost above and a lane in
[plan.md](plan.md). No code was written for them.
