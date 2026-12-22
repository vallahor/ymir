# Recurring pitfalls of agent work in this repository

Lane PYR, step 1. Data window: 2026-11-25 to 2026-12-05, main at `f2d0947ae`.

## Sources and limits

- Git: 1966 commits without merges; 71 have a subject that starts with Fix, Revert, Restore,
  Correct, Repair or "Update the" (the fix-like set). Classes come from a keyword match on the
  subject and body, so one commit can count in two classes.
- Gate: 42 folders `.ymir/local/runs/gate-*` in the main checkout; 18 have a failed step
  (test 11, headless 11, doc_check 3, no disk space 1).
- Mail: 9047 rows over the session tree. A count "M a/b" is a mail rows that contain the
  keyword and b worker reports with status `issues` that contain it. A keyword count is a
  measure of attention, not of faults.
- Runs: 1375 (done 1219, cancelled 131, failed 20). Reports: pass 546, issues 381, blocked 28.
- Lessons: 202 rows of the `lessons` entity (162 are decisions).
- Limit: the user's own messages in the main session cannot be read from this run (the
  transcript, the messages query and the session database all refuse a session outside the
  run's tree). User corrections are taken from the lessons, the decision files and the mail
  that the main session sent to lanes.
- Citation forms: a commit hash, `gate-<id>` (folder name), `m<id>` (mail id), `L<id>` (lesson
  id), `path:line` in this tree.

## Summary

Guard kinds: none, prose (file and line), lint, test, type, gate (a step that runs only after
the merge).

| Id | Pitfall | Count | Current guard |
|---|---|---|---|
| P1 | A lane picks its test filters by hand and misses tests of other areas | 11 of 42 gates fail in the test step | prose: AGENTS.md 49-51, 79; `test_impact` exists and no instruction names it |
| P2 | Model-visible text changes without its captures | 6 fix commits; 2 gates; M 883/28 | test (byte-equal captures); prose: AGENTS.md 58-59, zig-lang 327, engineering-checks 50-56 |
| P3 | Pixel and cell goldens are stale after a layout change | 9 fix commits; 3 gates; M 987/40 | test (`expect_golden`, 6 files); prose: ymir-ui |
| P4 | Headless scenarios fail or time out after the merge | 6 fix commits; 11 of 42 gates; M 570/31 | gate only |
| P5 | UI basics: spacing, alignment, wrap, a widget drawn twice | 8 fix commits; 1 lesson topic with 2 rows | lint `tools/ui_lint.zig` (43 allow rows); prose: ymir-ui (249 lines) |
| P6 | Duplicate widget ids | 1 fix commit; counter asserted in 13 test lines only | test (per site); a counter, not a failure |
| P7 | A skipped test reads as a pass | 6 fix commits; M 1202/84; 920 skip sites | prose: AGENTS.md 96-97, zig-lang 297 |
| P8 | Docs drift from the code | 3 of 42 gates; 2 fix commits; M 983/42 | lint `tools/gate/doc_check.zig`, run by the gate only |
| P9 | An effect runs before its admission check; a lock pass misses a form | 4 fix commits; 6 review blockers; M 212/17 | prose: zig-lang 248, 325; independent review |
| P10 | A test reaches real user state | 2 lessons; M 35/2 | prose: zig-lang 294 |
| P11 | A limit drops data without a sign | 2 fix commits; 1 review blocker | prose: zig-lang 245, 324 |
| P12 | Disk space, the Zig cache and `zig-pkg` | 1 gate; 1 lesson; M 454/8 | prose: AGENTS.md 92, 99-119; engineering-checks 105 |
| P13 | Races and flaky tests | 3 fix commits; 2 gates; M 373/22 | none (`test_times` measures time only) |
| P14 | A closed set is compared as text | M 273/7; 743 literal compares outside tests | prose: AGENTS.md 39-43, zig-lang 207, 323 |
| P15 | `anytype`, `anyerror`, `catch {}`, an inferred public error set, a discarded result | M 129; 1 review blocker; 131 + 8 + 47 + 92 sites | prose: zig-lang 226-231, 271, 321 |
| P16 | Style that `zig fmt` does not check: lines over 100 columns, names | 2492 long lines; 22 camel-case functions | prose: zig-lang 267-270, 319 |
| P17 | Lua or shell where Zig is the rule | 4 fix commits; 2 tracked files outside test data | prose: AGENTS.md 7-8, 26-38 |
| P18 | Words the project forbids in its own text | 1 fix commit; stale rule zig-lang 299 | lint for the listed docs only (`doc_check.zig:202`); prose: AGENTS.md 23-25 |
| P19 | A test that was not seen to fail, or a check made weaker | 1 brief that asks for it; review rule | prose: AGENTS.md 60-61, 66; zig-lang 307-312, 326 |
| P20 | Windows breaks | 4 fix commits | step `check_windows` (`build.zig:632`), not in the gate and not in any instruction |
| P21 | Work on a stale base; rework after conflicts | 99 mail rows with "Rework"; 131 cancelled runs | prose: AGENTS.md 49, 69; engineering-checks 80-93 |
| P22 | A claim without proof in a report | 381 of 955 reports have status `issues` | prose: engineering-checks 33-43; `done{checks}` |

## Details

### P1. Hand-picked test filters

A lane runs "the `-Dfilter` tests of the areas it touched" (AGENTS.md 49-51). The lane decides
what an area is. A change to shared text or a shared helper breaks tests of another area, and
the gate finds it after the merge.

- `gate-51cd2b3e`: 9 tests failed. A lane added an optional field to two tool texts and ran the
  tests of its own area; the request captures are tests of `runner process`.
- `gate-b5e6220d`: two `runner.process` handoff composition tests.
- `gate-41b7f274`: four tests in four areas (agent, harness script cache, read defs, app
  timeline).
- `build.zig:597-612`: the steps `test_<root>` and `test_impact -Dbase=BASE` select test roots
  from the diff. `grep -rn test_impact AGENTS.md .agents docs` gives one hit, in a design note
  (`docs/design/test-suite-value.md:273`). No rule tells a lane to run it.

### P2. Model-visible text without its captures

- Fix commits: `726c0fac4`, `3fed62fe0`, `315c4d61d`, `15b827af2`, `294cdd267`.
- `gate-51cd2b3e` (see P1); `gate-018a5c84`: `codemode.vm_golden_test` "the recorded scripts
  give the recorded text and calls" and a `helpers_test` case.
- `L48`: the live tool description was used as the source of a byte-equal text.
- Guard today: nine captures under `server/src/runner/testdata/model_request/`, compared by
  `server/src/runner/process.zig:14048-14080`; `server/src/codemode/vm_golden_test.zig`. The
  tests are exact. The fault is that the lane does not run them (P1) and that an update is
  manual: no step writes the new capture for review.

### P3. Stale pixel and cell goldens

- Fix commits: `496ceda85`, `cba3efc7c`, `accc86080` (9 in the class).
- `gate-25f376a4`: `components_test` "GalleryKit components page renders and handles clicks in
  pixels and cells". `gate-41b7f274`: `screens_test` "app timeline: the patches ... in cells".
  `gate-147f99b2`: `queue_test` "a queued prompt with images only draws chips and no bubble".
- Guard today: `expect_golden` in `ui/app/pages/chat/composer/composer_test.zig:27`, `host_test.zig:28`,
  `popup_test.zig:46`, `screens_test.zig:32`, `ui/ymui/gallery_test.zig:20`,
  `frame_test.zig:36`. Same shape as P2: exact tests that the lane does not select.

### P4. Headless scenarios after the merge

- Failed gates: `gate-147f99b2` (`themes_diff` exit 1, `sidebar_layout_followup` timed out
  after 180 s), `gate-842f7679` (`wave2_menus`), `gate-f2acb97f` (7 scenarios),
  `gate-25f376a4` (`terminal_close`, `themes_custom`), and 7 more with headless exit 1.
- Fix commits: `8d6a1871`, `068d4034`, `bdcff6cc`.
- Guard today: the gate step `zig build headless -Dgui -Doptimize=ReleaseSafe` (AGENTS.md 89).
  A lane has no rule and no selector for the scenarios that its files feed.

### P5. UI basics

- Fix commits: `0057d1b2e`, `bccf2d5e0`, `38efbe2ce`, `5bc96e4f9` (8 in the class).
- Lesson topic `ui`: the user keeps pointing out basic mistakes (spacing, alignment, widgets
  drawn twice); the fix was short rules in the skill and an audit list.
- Guard today: `tools/ui_lint.zig` (step `ui_lint`, `build.zig:512`) with 43 allow rows in
  `tools/ui_lint_allow.zon`; the rest is prose: `.agents/skills/ymir-ui/SKILL.md` rules E*, M*
  and A1 to A11.

### P6. Duplicate widget ids

- Fix commit `b231b2102`.
- `ui/ymui/context.zig:303` counts `duplicate_ids`; `ui/ymui/capture.zig:21` writes the count
  into a capture. 13 test lines assert it is 0 (`ui/app/pages/chat/composer/queue_test.zig:509`,
  `ui/ymui/elements_test.zig:686`, `ui/ymui/frame_test.zig:112`). A screen without such a line
  can ship a duplicate.

### P7. Skips that read as a pass

- Fix commits `068d4034`, `bdcff6cc` (a stale skip reason), `8d6a1871`.
- 920 `error.SkipZigTest` sites: 632 skip on Windows, 33 skip off macOS, 31 on a `SKIP`
  constant, 21 on a missing executable, 17 on a failed probe.
- Guard today: prose (AGENTS.md 96-97, zig-lang T6 at line 297). Nothing compares the skip
  count of a run with an expected list.

### P8. Docs drift

- `gate-82411d41` ("3 failures, 1 warnings"), `gate-842f7679`, `gate-ecc2bd55`.
- Fix commits `1392074c`, `69fd347b` (rows of a hand-kept table).
- Guard today: `tools/gate/doc_check.zig` (links, code pointers, cited tests, the wire schema,
  the plugin example, run blocks). It is good, and it runs only in the gate: AGENTS.md 51 says
  a lane does not run gate steps.

### P9. Effect before admission, and lock gaps

- Review blockers: CS-3 B1 (a filesystem probe ran before admission), `m3070` and `m3071`
  (a removed rule let the hard-lock pass miss forms), `m9768` (a hidden tree did not stop a
  Unix socket connection), `m8680` (a trusted plugin could be swapped to an unchecked native
  library), `m8760` (state paths and a trust fingerprint).
- Fix commit `9eedd184` (the io admission of whole-file opens).
- Guard today: prose (zig-lang C3 at 248, H6 at 325) and the independent review that
  AGENTS.md 61-62 requires. No type makes an unadmitted effect a compile error.

### P10. Tests that reach real user state

- `L51`: a test host under repository scratch used the live project and left servers running.
- `L52`: a unit test reached the real keychain.
- Guard today: prose (zig-lang T5 at 294).

### P11. Silent limits

- `d3662245e`: a skip list held 64 ids and dropped the rest.
- `m2830`: `server/src/policy/inline_code.zig:1059`, at `COMMANDS_MAX` the walk stops without
  a refusal.
- `9eedd184`: a byte limit was lost and restored.
- Guard today: prose (zig-lang C2 at 245, H5 at 324).

### P12. Disk, cache and `zig-pkg`

- `gate-c6af53c3-nospace`: test and conformance failed, three steps did not start
  (`NoSpaceLeft`).
- `L3`: `.zig-cache` grows until the disk is full. Mail: "zig-pkg" 454, "hash mismatch" 5.
- Guard today: 21 lines of prose (AGENTS.md 99-119), one rule with numbers (AGENTS.md 92), one
  skill rule (engineering-checks 105). A headless fixture has the text "disk below 13 GiB"
  (`tools/gate/headless_fixture.zig:2413`); the gate program has no disk check.

### P13. Races and flaky tests

- Fix commits `1ca943eb`, `bdcff6cc`, `d192baf0`.
- `gate-99b797b8` (`runner process: a turn that the wait tool ended writes a wait end line`),
  `gate-270047c7` (`session_catalog` spec test), two headless timeouts in P4.
- Guard today: none. `test_times` reports time, not repeat failures.

### P14. Closed sets compared as text

- Mail: "enum" 273/7, "mem.eql" 87/1. Tree: 945 compares of the form
  `std.mem.eql(u8, x, "literal")`, 743 outside test files.
- `build.zig:1824` and `:1839-1846` do it in the build script itself.
- Guard today: prose (AGENTS.md 39-43, zig-lang D6 at 207, H4 at 323) and a search command in
  `references/rules.md`.

### P15. Loose types and dropped errors

- `m2894`: `server/src/host/work.zig:451`, a publish result is discarded.
- Tree, outside tests: `anytype` 131, `anyerror` 8, `catch {}` 47, `pub fn` with an inferred
  error set 92, `orelse unreachable` 42. Mail: "anytype" 129.
- Guard today: prose (zig-lang S4, S5 at 226-231, C12 at 271, H2 at 321).

### P16. Style outside `zig fmt`

- 2492 lines over 100 bytes in tracked Zig files; 22 functions with a camel-case name.
- Guard today: prose (zig-lang C11 at 267-270, H1 at 319: "`zig fmt` does not split it: check
  with awk").

### P17. Lua or shell where Zig is the rule

- Fix commits `aee3528f`, `cea95fba`; user decision of 2026-12-02 (lesson 168, cited in
  AGENTS.md 30).
- Tracked today outside test data: `tools/codemode_bench_chunks.lua` (bench input, embedded
  by `tools/codemode_bench.zig:28`) and `examples/plugins/custom_wire_lua/plugin.lua` (a user
  plugin example). Both are allowed forms; nothing stops a new one.
- Guard today: prose (AGENTS.md 7-8, 26-38).

### P18. Forbidden words

- `tools/gate/doc_check.zig:202` holds the word list and applies it to the docs of its table.
  Code comments, skills, commit messages and AGENTS.md are outside it.
- zig-lang T7 (line 299) still requires an origin marker on tests; AGENTS.md 55-57 ended that
  requirement on 2026-12-03. The tree has 1596 such markers and 1079 "no ... test" notes. Two
  instructions disagree, and an agent that loads the skill follows the stale one.
- Fix commit `eae8219b5` (a hand-kept ledger).

### P19. Tests not seen to fail; weaker checks

- AGENTS.md 60-61 makes red-then-green the acceptance of a lane. One brief in the mail asks
  for a run against the base tree with the failure recorded.
- AGENTS.md 66 lists "a weaker check, a weaker test" as a review blocker.
- Guard today: prose (zig-lang T12, T13 at 307-312, H7 at 326). No tool runs a new test
  against the base.

### P20. Windows

- Fix commits `2b10014d` (added `check_windows`), `a7c00de3`, `f9d13f30`.
- `build.zig:615-633`: the step exists; its comment says the gate can call it later. The gate
  does not, and no instruction names it. 632 tests skip on Windows (P7), so a Windows fault
  shows only at a tester.

### P21. Stale base and rework

- `m488` (a lane's commit could not merge and needed rework on the new main), `m9577` (a
  steer to stop rereading and commit a rework). 99 mail rows contain "Rework"; 131 runs were
  cancelled.
- Guard today: prose (AGENTS.md 49 "from the merged main", 69; engineering-checks 80-93).

### P22. Claims without proof

- 381 of 955 reports have status `issues`; 28 are blocked.
- Guard today: engineering-checks 33-43 (owner of a known failure, unverified claims, proof
  per acceptance check) and the `checks` field of `done{}`.
