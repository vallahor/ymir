# Codemode, harness and policy inventory

This section records the initial source audit, not a test run. See
[the integrated results and open gates](handoff-1551.md) for the review and execution counts. The
inventory source is Zig `0ff4233` on
`ymir/yw_eaba5572851bc0c6`; the integration baseline is `b1d171b`. Do not merge
all of the former branch to acquire these IDs. Its 22 other ledger files contain
3,709 dispositions (3,549 missing, 61 mapped, 47 excluded, 33 differs, 19 blocked,
0 verified). Those are stale branch dispositions, not current results.

## Denominators

`discovered_codemode_harness_policy.tsv` at the inventory source has 923 data rows.
60 are **lua**, `native_eval/vm_golden/1` through `/60`. Keep those with their owner.
This checkout imports the other 863 IDs, with a provenance note in the evidence column. The parser's
assertion snippets
can be truncated; open the named Odin procedure before making a mapping.

Initial snapshot (before assertion review):

<table>
<tr>
<th scope="col">Area</th>
<th scope="col">Source entries without a table-row marker</th>
<th scope="col">Extracted table rows</th>
<th scope="col">Discovery IDs</th>
<th scope="col">Already in policy ledger</th>
<th scope="col">Unreviewed discoveries</th>
</tr>
<tr><th scope="row">codemode</th><td>172</td><td>86</td><td>258</td><td>0</td><td>258</td></tr>
<tr><th scope="row">harness</th><td>283</td><td>139</td><td>422</td><td>0</td><td>422</td></tr>
<tr><th scope="row">policy</th><td>74</td><td>109</td><td>183</td><td>6</td><td>177</td></tr>
</table>

The six overlaps are
`agent_core/test_inline_code_{scripts,heredoc_script,python,project_language,walk,dispatch}`.
At `b1d171b` policy already has 213 reference IDs plus 4 design IDs. The policy
union is 390 reference IDs, **not** 183 + 213; one is excluded. The existing ledger
reports 209/389 verified parity plus 4/4 design. Those statuses belong to its
owner; this audit did not certify any of them. Codemode and harness each have zero
verified. Importing the inventory contributes **zero** verified cases.

## Contract matrix and inventory gaps

<table>
<tr>
<th scope="col">Reference contract</th>
<th scope="col">What to inspect on Zig</th>
<th scope="col">What is not proved</th>
</tr>
<tr>
<th scope="row">
03 §§2.1–2.6, 2.12: streaming, preflight before effects, helper arguments, text and calls
</th>
<td>
<code>server/src/codemode/vm_golden_test.zig</code>, <code>codemode vm_golden: the recorded scripts
give the recorded text and calls</code> consumes a numbered recording
</td>
<td>
60 VM scripts are not 60 independent production host tests. Compare each original script and
assertions; record authorized differences separately. No new VM dispositions here.
</td>
</tr>
<tr>
<th scope="row">03b §8: text sent to the provider and error flag</th>
<td>
<code>server/src/runner/codemode_text_golden_test.zig</code>, <code>codemode text golden: each case
gives the recorded provider text and is_error</code>, compares normalized text and
<code>is_error</code> and requires the expected count and zero failures
</td>
<td>
Discovery has <code>agent_core/test_codemode_text_golden</code>, not 40 named child cases.
<code>testdata/codemode_text/golden.jsonl</code> has one tree plus 40 cases. Track those separately.
</td>
</tr>
<tr>
<th scope="row">03 §§2.7–2.8 and §7: file tools, search, scout, shell jobs</th>
<td>
422 IDs: 330 <code>harness</code>, 91 <code>agent_core</code>, one separate-run fixture
<code>testdata/scout_query/tests/price_test</code>
</td>
<td>
28 IDs for <code>harness/test_read_symbols_kinds</code> alone; a file-level citation cannot verify
them. Do not count the pricing fixture as a default-run pass. Headless tool output, stress
(<code>tools/codemode_stress.sh</code>) and <code>tools/native_eval_corpus/run.sh</code> are
separate runners, not certified by this list.
</td>
</tr>
<tr>
<th scope="row">03: differential host runner</th>
<td>
<code>tools/codemode_parity.lua</code>: 40 provider goldens + 60 VM scripts + 8 bench chunks = 108
two-server comparisons
</td>
<td>
Not 108 extra reference procedures. Differences need case, exact allowed value and decision. Windows
skip is not a pass.
</td>
</tr>
<tr>
<th scope="row">
07 §§3, 7, 14: check each read, edit and write at dispatch, including aliases and symlinks
</th>
<td>
<code>server/src/policy/check.zig</code>, <code>one check: symlinks are followed: a project through
a link, a link into ~/.ssh</code>: includes read through directory link, write through link, and
edit/write via dangling link. Uses <code>.io</code>, checks expected denials and safe <code>rm -rf
build</code>, then <code>expectEqualStrings("", out.items)</code>. Production <code>Resolver</code>
with <code>io</code> calls <code>server/src/policy/bash.zig</code> <code>real_path</code>; the
injected read-only resolver in <code>one check: the resolver gives the real path</code> is
<strong>not</strong> production filesystem coverage.
</td>
<td>
A pre-open policy decision is not the final open. §7 also requires checked parent and
last-component no-follow after a link swap. <code>server/src/search/confine.zig</code> is absent. No
exact read/edit/write race assertion established here. Policy owner owns symlink and hard-lock rows,
including the 34 IDs with source <code>locks_test.odin</code>.
</td>
</tr>
<tr>
<th scope="row">07 §§9–10: shell intent and OS containment</th>
<td>
<code>docs/security.md</code>: Seatbelt on macOS, bwrap and network namespaces on Linux, Windows job
object and exec approval
</td>
<td>
No native containment runs here. A macOS result cannot unblock Linux bwrap, Windows job/approval or
Windows symlink privileges. Do not mark a skipped host suite verified.
</td>
</tr>
<tr>
<th scope="row">01 §3.1 (report only): empty advertised methods serve none</th>
<td>
<code>ui/client/client.zig:served_of</code> returns <code>.full</code> for an empty list at the
integration baseline
</td>
<td>Capability mismatch, not a codemode disposition.</td>
</tr>
<tr>
<th scope="row">
08 §4.1 (report only): <code>x-ymir/plugin/list</code>, <code>/install</code>,
<code>/enable</code>, <code>/disable</code>, <code>/remove</code> (same prefix)
</th>
<td>
Zig-only host methods in 01 method table; not found as public method strings at the baseline
</td>
<td>
Track all five with host/plugin owners. An Odin <code>method_not_found</code> does not authorize
dropping them.
</td>
</tr>
</table>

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
and `docs/parity/ledger_harness.tsv` now contain the reviewed IDs. For policy update only
`docs/parity/ledger_policy.tsv`: match column 2
exactly, reuse existing IDs, and append new policy IDs there, **not** in a second
ledger. Discovery IDs automatically yield to their same-area dispositions. An
exact test declaration is necessary but not sufficient: inspect its case inputs
and assertions, and cite a passing commit and log before setting `verified`.
For differential execution (by its owner), run
`ymir-server script tools/codemode_parity.lua REF ZIG --fake FILE --out DIR` with private test
binaries and fixtures.
