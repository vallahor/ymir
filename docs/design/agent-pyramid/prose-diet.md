# Prose diet: each rule and its fate

Lane PYR, step 3. Old line numbers are those of the files at `f2d0947ae`. Pitfall ids are
those of [pitfalls.md](pitfalls.md); lane numbers are those of [plan.md](plan.md).

Classes:
- **enforced**: a type, the compiler, a lint, a test or a program holds the rule today. The
  prose can go, or stays only as a pointer.
- **enforceable**: a check can hold it; the lane is named. The prose stays until that lane
  lands.
- **judgment**: no check can hold it. It stays prose or review.

Sizes: AGENTS.md 119 to 104 lines. engineering-checks 107 to 128 (the new section "Verify a
change" adds 24, one bullet goes). zig-lang 333 to 335; its `references/build-test.md` takes
12 lines from AGENTS.md. reflect 90 to 91. codemode-style and ymir-ui: no edit.

The diet in this lane is small on purpose: a rule leaves the prose only when its check exists
on main. The second round is lane 16.

## AGENTS.md: old line to fate

| Old lines | Rule | Class | Fate in this branch |
|---|---|---|---|
| 5 | The wire is the one external contract | judgment | kept |
| 6 | Clients "not started yet" | stale | edited: the clause is removed (`ui/gui` has 272 tests) |
| 7-8 | No new `tools/*.lua` | enforceable (lane 7) | kept |
| 12-14 | Which skill to load | judgment | kept |
| 15 | The model for critical reviews | judgment (user decision) | kept |
| 16 | Where recorded choices are | judgment | kept |
| 17 | Save failed gate output | enforced: the gate writes `.ymir/local/runs/gate-SHA/` (old line 81); engineering-checks "Gate", first bullet | removed |
| 18 | Ask the catalog owner when a skill load fails | judgment; engineering-checks "Coordinator", last bullet says the same | removed (duplicate) |
| 19-20 | Pinned sources for drawing and kit states | judgment | kept |
| 21-22 | Names | enforceable (lane 7; 22 camel-case functions today) | kept |
| 23-25 | Describe code in its own terms | enforced for the listed docs (`doc_check.zig:202`); enforceable for comments and skills (lane 7) | kept |
| 26-30 | All project code is Zig | enforceable (lane 7) | kept |
| 31-36 | Lua is test data or a user plugin | enforceable (lane 7) | kept |
| 37-38 | One evaluator, no `io`, `os`, `require` | judgment (architecture) | kept |
| 39-43 | Closed sets are enums | enforceable: review hit `text_compare` of `diff_lint` now; types in lane 4 | kept |
| 44-45 | Commit message style | judgment | kept |
| 49-51 | What a lane runs before `done{}` | enforced in part: `verify_table`, `diff_lint` | edited: it names the two steps and the items of the handoff list that still need a read |
| 51-54 | The integrator's fast checks; the gate does not hold the merge | judgment (user decision) | kept |
| 55-57 | The end of the origin checks | judgment (user decision) | kept |
| 58-59 | Model-visible text: the tests are the contract | enforced (exact tests); the table now names them | kept |
| 60-62 | A test fails before the change; who gets a review | enforceable (lane 14) | kept |
| 63 | Measure before a speed lane | judgment | kept |
| 64-68 | What blocks a review; review after a rework | judgment | kept |
| 69 | New work is a new worker | judgment | kept |
| 70-72 | Read the decisions; a default route is not backlog | judgment | kept |
| 76 | Run `zig build` from the repository root | enforced: `zig build` finds `build.zig` in a parent folder (`cd server && zig build verify_table` ran) | removed |
| 77-78 | `zig build check` while you work | judgment | kept |
| 79 | Tests once, by filter | enforced in part | edited: it names `verify_table` |
| 80 | ReleaseFast for a speed claim | judgment | kept |
| 81-85 | The gate command; it runs after the merge | judgment (user decision) | kept |
| 86-89 | The commands of four gate steps | enforced: the step table `tools/gate/gate.zig:457-466` | replaced by one pointer to that table |
| 90-91 | HOME and TMPDIR of the gate | enforced: `tools/gate/gate.zig:322-323` | merged into the pointer; the reason stays |
| 92 | 13 GiB free, cache below 976562 KiB | enforceable (lane 10) | kept |
| 93-95 | The gate runs the shipped configuration | enforceable (lane 9, with the skip ledger) | kept |
| 96-97 | A skip is listed with its reason | enforceable (lane 9) | kept |
| 101-105 | Each worktree has its own cache; delete before cleanup | judgment (the harness holds the cleanup) | merged into one bullet |
| 106-107 | Clean build with private caches | duplicate of `build-test.md` section 3 | removed |
| 108-109 | An empty cache variable | judgment | moved to `build-test.md` section 3 |
| 110-114 | `zig fetch` and "hash mismatch" | judgment | one line kept; the repair moved to `build-test.md` |
| 115-116 | `zig-pkg/` per worktree | judgment | merged into the first bullet; the size moved |
| 117-118 | The clean-fetch build | judgment | moved to `build-test.md` |
| 119 | Zig never prunes its caches | duplicate of `build-test.md` section 3 | removed |

## zig-lang (SKILL.md)

| Rule | Class | Guard today, or the lane |
|---|---|---|
| Lines 87-128, old form to new form | enforced (compiler; the dagger rows compile) | kept: it saves compile rounds |
| D1, D3, D5 | judgment | review |
| D2, D4 (no stored pointer or callback), H3 | enforceable, review level | a field-type rule in `diff_lint` (lane 5 follow-up) |
| D6, H4 | enforceable | `diff_lint` `text_compare` (review); enums in lane 4 |
| S1, S2, S3, S6, S7, S8 | judgment | review |
| S4 | enforced, review level | `diff_lint` `error_set_inferred` |
| S5 | enforced for `catch {}` (`diff_lint`, fail) | `_ =` on an error union: not checked |
| C1, C4, C5, C6, C8, C9 | judgment | review |
| C2, H5 | judgment | P11: a scan cannot see a missing error at a limit |
| C3, H6 | enforceable by a type | lane 1 |
| C7 | judgment | a token scan cannot see recursion |
| C10 | enforceable, review level | 439 `usize` fields today; a field-type rule (lane 5 follow-up) |
| C11 | enforced for line length (`diff_lint`, fail); names enforceable | lane 7 |
| C12, H2 | enforced, review level | `diff_lint` `any_type`, `any_error` |
| M1 to M4 | judgment | review; M3 by an allocation count in a test |
| T1, T2 | judgment | the count in the test summary |
| T3 | enforced, review level | `diff_lint` `orelse_unreachable` in `_test.zig` files; `.?` not checked |
| T4, T9 | enforceable | a rule for test blocks (lane 5 follow-up) |
| T5 | enforceable by a type | lane 2 |
| T6 | enforceable | lane 9 |
| T7 (299-300) | stale | edited: retired, as AGENTS.md 55-57 says |
| T8, T10, T11, T13 | judgment | review |
| T12, H7 | enforceable | lane 14 |
| H1 (319-320) | enforced | edited: the awk command gives way to `diff_lint` |
| H8 | enforced for the captures | `verify_table` contract filters |
| H9 | judgment | review |
| Lines 313-317, the intro of the handoff list | - | edited: run `diff_lint` first, then read the diff |

## engineering-checks

| Old lines | Rule | Class | Fate |
|---|---|---|---|
| 10-15 | Read the latest decision; map an approval to its items; list blocking decisions | judgment | kept |
| 16-17 | One writing lane per file | enforced in part (`claim{paths}`) | kept |
| 18-20 | What a brief holds | judgment | kept |
| 21-27 | Corrections, quota stops, skill reload | judgment | kept |
| 31-32 | Visual commits apart | judgment | kept |
| 33-34 | A known failure gets an owner | judgment | kept |
| 35-38 | Third same failure | enforceable in the harness (it sees the repeated command) | kept; no lane yet |
| 39-43 | Unverified claims; proof per acceptance check | enforced in part (`done{checks}`); lane 6 | kept |
| 44-49 | Test the production path; file identity | judgment | kept |
| 50-52 | Change tests with behaviour | enforced (exact tests) once the lane runs them: `verify_table` | kept |
| 53-56 | Only callable names in model-visible text | enforceable (a test that resolves each name in a hint against the registry) | kept; no lane yet |
| 57-59 | Classify by structured data | judgment; `text_compare` gives a review hit | kept |
| 61-78 | Review: refute first | judgment | kept |
| 82-93 | Integrator: frozen queue, ancestry, dropped work | judgment | kept |
| 96-98 | Copy failure logs before cleanup | enforced in part (the gate run folder) | kept |
| 99-101 | Disjoint mutable paths per lane | judgment | kept |
| 102-104 | Pin outside executables by SHA | stale: AGENTS.md 55-57 ended the runs that used them | removed |
| 105-107 | Disk check at build start | enforceable (lane 10) | kept |
| new | "Verify a change" | - | added: how to use the generated table, the contract tests, what the table does not cover |

## reflect

| Old lines | Rule | Class | Fate |
|---|---|---|---|
| 20-59 | Inventory, measure, read the rows behind a count | judgment | kept |
| 60-61 | `query{}` cannot read the `checks` entity | a tool fault, not a rule | kept; the fix is in the server |
| 63-70 | Score a candidate | judgment | kept |
| 76-80 | Choose the smallest form | judgment | edited: a type and a check come before a line of prose; "a project script in `tools/*.lua`" became a Zig program, as AGENTS.md 26-30 requires |
| 82-90 | Approval for model-visible text; the report | judgment | kept |

## codemode-style (no edit)

| Rule | Class | Guard today |
|---|---|---|
| CM1, CM2, CM3, CM4 (batch the reads, one scout, whole definitions) | judgment | the harness prints a guide line after a split read |
| CM5, CM6 (process in Lua, bound the output) | enforced in part | the harness cuts long output and keeps a spill file |
| CM7 (exact text, one `edits` list) | enforced | `edit` refuses text that does not match once |
| CM8 (check in the call that edits) | enforced in part | the guide line "Changed since the last verification" |
| CM9 (read each outcome) | enforced | an unread failure stops the run before the next effect |
| CM10 (send only what did not run) | enforced in part | effects do not run after a failure; the trace lists what ran |
| CM11 (no shell for a read or a search) | enforced in part | a hint names the native call after a shell read |
| CM12 (ask for the contract) | enforced | a wrong field is named with the valid fields |

The rules that the harness already holds (CM7, CM9, CM12) can shrink to one line each. That
edit changes text a model reads at load, so it waits for the user (lane 16).

## ymir-ui (no edit)

| Rule | Class | Guard today, or the lane |
|---|---|---|
| E1 to E4 | judgment | - |
| P1 to P7 | judgment | frame tests per screen |
| M1 to M8, M10 | judgment (a measuring method) | - |
| M9 | enforced in part | the pixel and cell golden tests; their tolerance was not checked |
| V1 to V4 | layer 5 | the user approves an image |
| K1, K2, K5, K6 | judgment | - |
| K3 (no removed widget) | enforceable | a name list in `ui_lint` (lane 8) |
| K4 (a kit component with its gallery entry and doc row) | enforceable | a check of `ui/ymui/kit/*.zig` against the gallery and `docs/ymui-kit.md` (lane 8) |
| D1 (tokens only) | enforced in part | `ui_lint` counts raw sizes against 43 allow rows |
| D2 (the scale) | enforceable by a type | whether every inset takes the token type was not checked |
| D3, D4, D12 | enforceable | frame tests; a row rule in `ui_lint` (lane 8) |
| D6 (a fill token is not a text colour) | enforceable by a type | lane 8 |
| D5, D7 to D11 | judgment | - |
| A1 to A11 (approved scenes) | enforceable | one frame test per decision; which exist was not checked |
