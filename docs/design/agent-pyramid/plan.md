# Plan: lanes, top of the pyramid first

Lane PYR, step 4. Each lane is one topic of 25 to 60 turns from the merged main. Pitfall ids
and data are in [pitfalls.md](pitfalls.md) and [placement.md](placement.md); the prose that a
lane lets us delete is in [prose-diet.md](prose-diet.md).

"Decision" marks a lane that waits for the user. The others can start.

| # | Layer | Lane | Pitfalls | Decision |
|---|---|---|---|---|
| 1 | 1 | An admission value for harness effects | P9 | yes |
| 2 | 1 | Test builds refuse real user state | P10 | no |
| 3 | 1 | A duplicate widget id fails the test frame | P6 | no |
| 4 | 1 | Tool names and provider names are enums | P14 | no |
| 5 | 2 | Merge the diff lint and the verification table | P1, P2, P15, P16 | no |
| 6 | 2 | The lane check of the harness runs both | P1, P21, P22 | yes |
| 7 | 2 | A repository lint: languages, words, names | P17, P18, P16 | no |
| 8 | 2 | `ui_lint`: removed widgets, open rows, colour types | P5 | no |
| 9 | 2 | A skip ledger in the gate | P7 | no |
| 10 | 2 | A disk check program | P12 | no |
| 11 | 2 | The gate runs `check_windows` | P20 | yes |
| 12 | 3 | Table rows for docs and headless scenarios | P8, P4 | no |
| 13 | 3 | A step that writes a new capture for review | P2, P3 | yes |
| 14 | 3 | A step that proves a new test red on the base | P19 | yes |
| 15 | 3 | A step that repeats a named test | P13 | no |
| 16 | 4 | Prose diet, second round | all | yes |

## Lanes

### 1. An admission value for harness effects (decision)

- Data: 6 review blockers (CS-3 B1, `m3070`, `m3071`, `m9768`, `m8680`, `m8760`), fix commit
  `9eedd184`. The guard today is zig-lang C3 and an independent review.
- Work: first a design note (one lane): a value that only the policy check can make, and that
  each function with an effect (read, open, run, connect) takes as a parameter. Then one lane
  per effect family.
- Acceptance: a test that calls an effect function without the value does not compile (a
  `checks/` file proves it); the policy tests pass; an independent review, as AGENTS.md
  requires for policy changes.
- Decision: the API of the harness changes in many call sites. The user chooses whether to
  start, and the order of the effect families.

### 2. Test builds refuse real user state

- Data: `L51`, `L52`; zig-lang T5 is prose.
- Work: find the two choke points (the keychain reader, the state path resolver). In a test
  build each returns a named error unless the test injected a fake.
- Acceptance: a new test that asks for the real keychain and for the live project folder gets
  the error (red before the change); `zig build test_server -Dfilter=<the area>` passes.

### 3. A duplicate widget id fails the test frame

- Data: `b231b2102`; `ui/ymui/context.zig:303`; 13 assert lines.
- Work: the shared test screen checks `duplicate_ids == 0` at the end of each frame, with one
  option for the test that makes a duplicate (`ui/ymui/frame_test.zig:415`).
- Acceptance: a new test that draws one id twice fails without the option; `zig build
  test_ymui` and `test_app` pass; the per-site assert lines are deleted.

### 4. Tool names and provider names are enums

- Data: `diff_lint` found 14 true text compares in 40 merges: `"bash"` and its argument keys
  in `server/src/codemode/codemode.zig` (8 lines), provider names in
  `server/src/runner/process.zig:2719-2720`, a kill cause in `helpers.zig:5652`.
- Work: one cluster per lane. Decode at the edge with one table lookup; `switch` inside.
- Acceptance: `diff_lint --all server/src/codemode` gives a lower `text_compare` count than
  595 for `server/src`, with the before and after numbers in the report; the contract tests
  pass with no capture change.

### 5. Merge the diff lint and the verification table

- Data: prototypes A and B in placement.md. Branch `ymir/yw_41ba4ee60194d0e2`, commits
  `b34eb1337` and `e37e81a03`.
- Work: none beyond the merge. Follow-ups in the same file, each a small lane: a field-type
  rule (D2, D4, C10), a rule for test blocks (T4, T9), test code inside source files for
  `text_compare`.
- Acceptance: `zig build check` exit 0; `zig build test_tools -Dfilter="diff lint"
  -Dfilter="verify table"` 16 tests pass; `zig build diff_lint -Dbase=<base>` exit 0 on the
  merge.

### 6. The lane check of the harness runs both (decision)

- Data: 11 of 42 gates failed in the test step; 381 of 955 reports have status `issues`;
  99 mail rows about rework.
- Work: the codemode lane check (`steps{base=...}`) runs `diff_lint` and takes its filters
  from `verify_table`. `done{}` reports how many commits the lane's base is behind main.
- Acceptance: a test of the lane check with a fixture diff that touches `server/src/runner`
  shows the contract filter in the commands it runs; a fixture with a stale base shows the
  count.
- Decision: this changes the text of a helper that a model sees. The reflect skill says such a
  change needs the user's approval and a same-task bench.

### 7. A repository lint: languages, words, names

- Data: 2 tracked Lua files outside test data; the word list of `doc_check.zig:202` covers 25
  docs only; 22 camel-case functions.
- Work: one Zig program and a step. It fails on a tracked `*.lua` or `*.sh` outside an allow
  list of folders, on `@embedFile` of a Lua file outside tests, and on a listed word in a code
  comment or a skill. Names are a review hit.
- Acceptance: tests for each rule with a hit and a clean case; the step exits 0 on main; it
  runs in `check`.

### 8. `ui_lint`: removed widgets, open rows, colour types

- Data: 8 fix commits; the lesson topic `ui`; ymir-ui K3, D4, D6.
- Work: a name list for removed widgets; a rule for a row that is still open when the next
  one begins; then a lane that gives fill colours and text colours two types.
- Acceptance: each rule has a red test; `zig build ui_lint` exits 0 with no new allow row.

### 9. A skip ledger in the gate

- Data: 920 skip sites; 6 fix commits; mail 1202/84.
- Work: the gate test step lists the skipped names and compares them with a ledger file (name
  and reason). A skip that is not in the ledger fails the step; a ledger row with no skip is a
  stale row.
- Acceptance: a gate test with a fixture log that holds a new skip fails; the gate passes on
  main with the ledger of that tip.

### 10. A disk check program

- Data: `gate-c6af53c3-nospace`; `L3`; AGENTS.md 92 has the two numbers.
- Work: a Zig program with the free-space floor and the cache cap as named constants. The gate
  runs it first; `zig build disk` runs it by hand.
- Acceptance: tests for below, at and above each limit; the gate summary shows the two
  readings.

### 11. The gate runs `check_windows` (decision)

- Data: 4 fix commits; 632 tests skip on Windows; the step exists (`build.zig:632`) and
  nothing calls it.
- Work: measure the step's time and peak memory first; then add it to the gate step table.
- Decision: the gate gets longer. The user chooses after the measurement.

### 12. Table rows for docs and headless scenarios

- Data: doc_check failed in 3 of 42 gates and headless in 11.
- Work: `verify_table` prints `zig build doc_check` when the diff touches `docs/` or a file a
  doc cites. For headless: first read the 11 failed gates and map each failed scenario to the
  files of its commit; add the row only if the map is stable.
- Acceptance: a test with a fixture name list for each row; the measurement table for the
  headless map in the report.

### 13. A step that writes a new capture for review (decision)

- Data: 6 fix commits; `gate-51cd2b3e`; nine capture files under
  `server/src/runner/testdata/model_request/`.
- Work: a build option that makes the capture tests write the new bytes to the capture files
  instead of failing. The lane then reads `git diff` of the captures and commits them with the
  change.
- Decision: an update switch makes a blind update possible. AGENTS.md 58-59 says a change of
  model-visible text is deliberate. The user chooses whether the switch exists, and whether
  pixel goldens get the same (ymir-ui V1 to V4 keep the approval with the user).

### 14. A step that proves a new test red on the base (decision)

- Data: AGENTS.md 60-61 makes red then green the acceptance of a lane; zig-lang T12 is a
  manual method.
- Work: a step that takes a test name, builds the base tree with the lane's test files and
  keeps the failing log in the run folder.
- Decision: the cost is a second build tree (minutes, and gigabytes against the disk floor of
  P12). The user chooses between this step and the manual method.

### 15. A step that repeats a named test

- Data: 3 fix commits; `gate-99b797b8`, `gate-270047c7`; two headless timeouts.
- Work: `zig build test_repeat -Dfilter=NAME -Dcount=N` on the test runner protocol that
  `tools/test_times.zig` already uses. It reports the pass count.
- Acceptance: a test with a fixture that fails every third run reports the count; the step is
  named in the "Verify a change" section for a test with a thread, a timer or a child process.

### 16. Prose diet, second round (decision)

- Work: after each lane above lands, delete the lines that prose-diet.md marks for it. Shrink
  the codemode-style rules that the harness already holds (CM7, CM9, CM12) to one line each.
- Acceptance: each deleted line names the check that holds it; the skill loads by name.
- Decision: codemode-style is text a model reads at load; the user approves the shorter form.

## Order

Lanes 5, 3, 7, 9 and 10 are small and independent: start them first. Lane 2 and lane 4 follow.
Lane 1 is the largest gain against review blockers and needs the design note and the user.
Lanes 6, 11, 13, 14 and 16 wait for a decision.
