# Codemode, harness and policy inventory

This section records the initial source audit, not a test run. See [the integrated results and open gates](handoff-1551.md) for the review and execution counts. The inventory source is Zig `0ff4233` on
`ymir/yw_eaba5572851bc0c6`; the integration baseline is `b1d171b`. Do not merge
all of the former branch to acquire these IDs. Its 22 other ledger files contain
3,709 dispositions (3,549 missing, 61 mapped, 47 excluded, 33 differs, 19 blocked,
0 verified). Those are stale branch dispositions, not current results.

## Denominators

`discovered_codemode_harness_policy.tsv` at the inventory source has 923 data rows.
60 are **lua**, `native_eval/vm_golden/1` through `/60`. Keep those with their owner.
This checkout imports the other 863 IDs, with a provenance note in the evidence column. The parser's assertion snippets
can be truncated; open the named Odin procedure before making a mapping.

Initial snapshot (before assertion review):

| Area | Source entries without a table-row marker | Extracted table rows | Discovery IDs | Already in policy ledger | Unreviewed discoveries |
|---|---:|---:|---:|---:|---:|
| codemode | 172 | 86 | 258 | 0 | 258 |
| harness | 283 | 139 | 422 | 0 | 422 |
| policy | 74 | 109 | 183 | 6 | 177 |

The six overlaps are `agent_core/test_inline_code_{scripts,heredoc_script,python,project_language,walk,dispatch}`.
At `b1d171b` policy already has 213 reference IDs plus 4 design IDs. The policy
union is 390 reference IDs, **not** 183 + 213; one is excluded. The existing ledger
reports 209/389 verified parity plus 4/4 design. Those statuses belong to its
owner; this audit did not certify any of them. Codemode and harness each have zero
verified. Importing the inventory contributes **zero** verified cases.

## Contract matrix and inventory gaps

| Reference contract | What to inspect on Zig | What is not proved |
|---|---|---|
| 03 §§2.1–2.6, 2.12: streaming, preflight before effects, helper arguments, text and calls | `server/src/codemode/vm_golden_test.zig`, `codemode vm_golden: the recorded scripts give the recorded text and calls` consumes a numbered recording | 60 VM scripts are not 60 independent production host tests. Compare each original script and assertions; record authorized differences separately. No new VM dispositions here. |
| 03b §8: text sent to the provider and error flag | `server/src/runner/codemode_text_golden_test.zig`, `codemode text golden: each case gives the recorded provider text and is_error`, compares normalized text and `is_error` and requires the expected count and zero failures | Discovery has `agent_core/test_codemode_text_golden`, not 40 named child cases. `testdata/codemode_text/golden.jsonl` has one tree plus 40 cases. Track those separately. |
| 03 §§2.7–2.8 and §7: file tools, search, scout, shell jobs | 422 IDs: 330 `harness`, 91 `agent_core`, one separate-run fixture `testdata/scout_query/tests/price_test` | 28 IDs for `harness/test_read_symbols_kinds` alone; a file-level citation cannot verify them. Do not count the pricing fixture as a default-run pass. Headless tool output, stress (`tools/codemode_stress.sh`) and `tools/native_eval_corpus/run.sh` are separate runners, not certified by this list. |
| 03: differential host runner | `tools/codemode_parity.lua`: 40 provider goldens + 60 VM scripts + 8 bench chunks = 108 two-server comparisons | Not 108 extra reference procedures. Differences need case, exact allowed value and decision. Windows skip is not a pass. |
| 07 §§3, 7, 14: check each read, edit and write at dispatch, including aliases and symlinks | `server/src/policy/check.zig`, `one check: symlinks are followed: a project through a link, a link into ~/.ssh`: includes read through directory link, write through link, and edit/write via dangling link. Uses `.io`, checks expected denials and safe `rm -rf build`, then `expectEqualStrings("", out.items)`. Production `Resolver` with `io` calls `server/src/policy/bash.zig` `real_path`; the injected read-only resolver in `one check: the resolver gives the real path` is **not** production filesystem coverage. | A pre-open policy decision is not the final open. §7 also requires checked parent and last-component no-follow after a link swap. `server/src/search/confine.zig` is absent. No exact read/edit/write race assertion established here. Policy owner owns symlink and hard-lock rows, including the 34 IDs with source `locks_test.odin`. |
| 07 §§9–10: shell intent and OS containment | `docs/security.md`: Seatbelt on macOS, bwrap and network namespaces on Linux, Windows job object and exec approval | No native containment runs here. A macOS result cannot unblock Linux bwrap, Windows job/approval or Windows symlink privileges. Do not mark a skipped host suite verified. |
| 01 §3.1 (report only): empty advertised methods serve none | `ui/client/client.zig:served_of` returns `.full` for an empty list at the integration baseline | Capability mismatch, not a codemode disposition. |
| 08 §4.1 (report only): `x-ymir/plugin/list`, `/install`, `/enable`, `/disable`, `/remove` (same prefix) | Zig-only host methods in 01 method table; not found as public method strings at the baseline | Track all five with host/plugin owners. An Odin `method_not_found` does not authorize dropping them. |

Other large unmapped families include `agent_core/test_query_session_scope` (48 IDs),
`agent_core/test_codemode_desc_examples` (24), `agent_core/test_secret_mask_shapes`
(20) and `agent_core/policy_match_file_test` (17). Procedure, table, JSONL,
headless, corpus, benchmark and design counts measure different things; do not
sum them into a percentage. The manifest is a lower bound, not complete discovery.

## Odin reference snapshots

Read `/Users/vallahor/projects/odin/ymir` by object ID. Main moved from `a0301b53d`
to `2b6ac8049` during the audit. The latter adds the B4 failure-fixture and private
marker rules (`c56297da0`); its other change concerns the store. From `65c4b63f8`
(the main tip at the Zig inventory commit time) to `2b6ac8049` the five commits
change design docs only: no fixture, implementation or test file changed. This
includes the helper-rename/discovery clarification in `8bf72455a`. The independent
design baseline `a987fa1b8` in 03 §2.11 is older: the VM JSONL still has 60 lines,
but lines 37 and 42 changed and the 41-line provider golden file was added. Equal
line counts do not establish equal cases. The TSV itself records paths and lines,
not an Odin commit; the commit-time snapshot is not proof of its extraction SHA.

## Integration

Run from the root with an existing binary (no build):

```
ymir-server script tools/parity_ledger.lua
ymir-server script tools/parity_ledger.lua --scope codemode,harness,policy
```

The first command checks structure and prints counts. The second must fail until
all selected reference IDs have reviewed dispositions (857 unreviewed at the
baseline). To see one queue, use `--scope harness`, `codemode` or `policy` alone.
An empty `--scope ''` is invalid (exit 2). The build wrapper, when builds are
allowed, is `zig build parity_ledger -- --scope codemode,harness,policy`.

Keep the discovery file as the checklist. `docs/parity/ledger_codemode.tsv`
and `docs/parity/ledger_harness.tsv` now contain the reviewed IDs. For policy update only `docs/parity/ledger_policy.tsv`: match column 2
exactly, reuse existing IDs, and append new policy IDs there, **not** in a second
ledger. Discovery IDs automatically yield to their same-area dispositions. An
exact test declaration is necessary but not sufficient: inspect its case inputs
and assertions, and cite a passing commit and log before setting `verified`.
For differential execution (by its owner), run `ymir-server script tools/codemode_parity.lua REF ZIG --fake FILE --out DIR` with private test binaries and fixtures.
