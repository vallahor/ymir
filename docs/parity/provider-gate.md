# Provider assertions for VM cases 42 and 43

This gate compares the tool message delivered to the provider by two isolated hosts. It does not use the VM fake's tool echo as a provider result. `tools/codemode_parity.lua` checks `is_error=false` on both arms, then splits each **complete** message into assertion rows. It rejects a missing or extra row, a wrong reference span, and a mismatch anywhere in the expected row. Agreement between the two hosts cannot bypass a changed contract. The unchanged input scripts still come from VM rows 42 and 43.

## Gate result

The run at `4445175` passed 40/40 provider rows for case 42 and 75/75 for case 43. Each also passed its independent `is_error` check. Cases 17 and 57 passed their exact B5 and B4 comparisons. No selected case failed to run. As a negative control, the pre-fix candidate failed precisely g1, g2, g4, g7 and d1 in the comparison of case 43 before the rename-note change.

The native VM compared the complete expected text and ordered calls: 60 passed, 0 failed. `zig build check -j1` passed 77/77 steps. The affected test selection passed 26/26 tests. The tested `ymir-server` has SHA-256 `a46a40f3d53a0974b30676995e0932947c6f17c148f11b9d410cbbfdf17891cb`.

Artifacts are in `.ymir/local/runs/yw_e5f29098d4998937/` in the project root: `differential.log` (one verdict per row), `captures/` (complete normalized messages), `negative43.log`, `check.log`, `affected.log` and `vm.log`. These results close the two provider differences in the original audit; they do not establish parity for other missing assertion sets.

Cross-target `check` passed 78/78 steps for `x86_64-linux-gnu` and 39/39 for `x86_64-windows-gnu` (compile checks only). Formatting passed. `doc_check` reported 0 failures and one existing security-contact warning. The combined conformance and doc-check invocation exited 1 on conformance; the combined log did not retain the failed case name. The isolated `tools/conformance.lua` run with the same binary then passed 171/171. The full Zig suite remains the integration gate, not a claimed result of this worktree.

## Discovery (case 42)

[`tools/parity_vm42.json`](../../tools/parity_vm42.json) is the per-row table: assertion, inclusive reference lines, expected bytes and source. No `expected` member means the whole indicated row must equal the live reference. Rows for known tools pin the catalog schema, including field order, required flags, description and the encoded contract. Rows for helpers cite argument validation and result construction. They do not derive the expectation from a provider capture. The [audit table](provider-assertions.md) gives the pre-fix line numbers of both captures.

B3:250–261,271 distinguishes the callable tools of the current session from helper aliases. In particular, `tools.check` falls back to `check` when no catalog tool owns the name. `async` does not supply a helper fallback. The old names `wait_mail`, `wait_workers` and `step_done` have no call binding in this implementation. Their replacements are `wait{mail=true}`, `wait{ids=...}` and `close{}` (#447, §2.12:218–227). Tests check both absence and the exact discovery errors; discovery does not invent a callable alias.

## Helpers (case 43)

Each label in the table below has its own comparison, including each public and retained trace call. “R” means the inclusive lines of the live reference. The expected value is the entire row: the label, `pcall` result, type and value, including continuations and JSON. The Git rows compare live repository values, not a hard-coded branch or commit hash.

| Assertion | Source and expected value |
|---|---|
| o1, o2, o3, o4 | R1–2, R3–4, R5, R6: exact outline results |
| r1, r2, r3, r4 | R7–8, R9–10, R11, R12: exact region results |
| s1 … s7 | R13 … R19: exact stack results |
| g1 | R20–25: branch and head, status, recent commit, diff counts and check |
| g2 | R26: status failure in `ROOT/d`, with exit 128 |
| g3 | R27: conflicting `cwd` |
| g4 | R28–32, plus the B9:373 `(took bse as base)` note before the value. Branch, base, fork, counts, status, diff, check and hunks must still match. |
| g5, g6 | R33, R34: exact argument errors |
| g7 | R35–40: same full state report as g1 |
| d1, d2 | R41 (`unknown commit "r"`), R42 (unknown field) |
| q1, q2 | R43–44, R45–46: both text and encoded results |
| q3 | B9:375–379; reject `zz`, with the search fields from R47 |
| q4, q5, q6 | R50, R51–53, R54: exact errors, correction note and result |
| l1 … l5 | R55 … R59, including the empty items result |
| l6 | B9:360–361,375–379; reject `zzz` before validating `since`; field order from R61 |
| l7 | B9:367–374 `(took abuot as about)` then B6:341–343 `no lesson about x` |
| w1, w2 | R63, R64: exact errors |
| w3 | B9:360–361,375–379; reject `zz` before checking the symptom; field order from R66 |
| w4, w5 | R66, R67: exact errors |
| c1 … c7 | R68 … R74, including the boolean values and validation errors |
| Separator, header | R75 empty; R76 updated from 12 to 21 calls |
| Public bash calls | B6:331–336; script lines 15, 16, 17, 21 read processes; 22, 23, 25, 28, 29 read Git. Lines 23 and 29 have `expected fail`; the others have `ok`. All have effect `-`. |
| Retained calls | R77 … R88, unchanged and ordered: five lesson calls and seven claim calls |
| Balance, verification, guide | R89, R90, R91, exact to EOF |

B6:337–344 keeps search, lessons and lesson on the coordination interface. The VM golden test compares **all ordered names and arguments** at that boundary. The provider run verifies the real empty-project results. A trace line on its own does not establish its arguments.
