---
name: engineering-checks
description: Plan parallel work, verify lane results, and check commits before a merge.
---

# Engineering checks

## Coordinator (main or supervisor)

- Before using a named model, tool or setting, read the latest user decision and lessons.
  Compare the full ID and options with the launch request and the active run. Stop on a mismatch.
- Before a launch, search the backlog, lessons and run notes for decisions on the subject of the
  brief, and compare the brief and each specification it names with them. Cite the decisions that
  apply. Correct an old specification in its own text; do not only add a correction after it.
- In a brief, keep "the user decided" (with its source) apart from "the coordinator infers". Do
  not add a prohibition that the user did not give. Take lists (languages, tools, files) from the
  code, not from memory.
- Map a quoted approval to every item in the quote, and no others. Record the item IDs and
  artifact versions beside the reply. Ask only about items the reply leaves ambiguous.
- Before an unattended period, list decisions that block the queue. Send one question with the
  options, evidence and last useful reply time. Mark what can proceed without an answer.
- Give each file or area one writing lane. Compare the path lists before launch; when an overlap
  appears, transfer the claim or sequence the edits before either lane writes.
- Put the base, scope, exclusions, acceptance checks, handoff, turn limit and cost limit in the
  brief. At each milestone compare usage and open items with the limits. Split or stop at the
  first limit; put new scope in a new brief.
- Send corrections while the lane can act. Check delivery and the revised handoff before close.
  Put undelivered work in the next brief; do not treat a queued message as an instruction read.
- At a quota stop, name a resume owner and set a wake-up for the local reset time. At reset,
  resume authorized lanes; record their first new event or the blocker. Do not retry early.
- For a required skill update, test a load by name in the active catalog. Have each affected
  lane reload before more work and cite the changed instruction from its load result. If the
  old text returns or the name is absent, pause that work until the catalog owner fixes it.

## Lane

- Keep visual changes and their tests apart from non-visual commits. Inspect each staged diff;
  verify the non-visual series builds without a pending image or its drawing changes.
- Give a known failure an owner at first sight: record the base, command, failed assertion and
  next check. Get the handoff onto the owner's work list before reporting it as pre-existing.
- **Third same failure.** When one check fails the same way a third time, stop retrying.
  Write the failure, the two earlier attempts and what each changed. Then change the approach
  (question the assumption or the boundary that owns the fault) or escalate once, with that
  record. Do not run the check a fourth time unchanged.
- Mark a claim without primary evidence unverified. Do not repeat it as a result. Link the
  command, commit and first failed assertion; distinguish setup failure from test execution.
  Compare suspect warnings with a passing log before assigning cause.
- At handoff, list the result and proof for each acceptance check at the submitted commit.
  Report pass only if all pass; report issues for failures or blocked for missing proof.
- **Test the production path.** Start at the public constructor or entry point. Fake only
  external effects. Run one normal case and one refused capability case; check that a reported
  capability can do the work, not just that its executable exists.
- **Detect file changes by identity and content.** Read the identity and content from the
  same open file. Test a replacement and an in-place edit that preserve size and mtime;
  check that both trigger a reload.
- **Change tests with behavior.** Update affected assertions and fixtures in the same commit
  as the change, including output consumers. Run the affected tests by name. After a fix,
  rerun the failed cases to reach the assertions after the first failure.
- **Name only callable bare globals in model-visible text.** Trigger the changed hint or
notice in each affected tool mode (prefer `read{}`, `edit{}`, `write{}`, `grep{}`, `files{}`, `symbols{}`, `db{}`,
  `git{}`, `pr{}`, `issue{}`, `run{}`, `help()`, `continue{}`; never emit `tools.*` prefixes).
  Resolve its call names and arguments against the active registry; exercise the calls in a
  fixture without live effects. When exact wording must match a pin, compare the rendered bytes
  with that source revision, not with the current host help.
- **Classify by structured data, not message substrings.** Use an error code, status or typed
  cause. Test that changing the wording or inserting a status-like number in a message leaves
  the retry and failure cause unchanged for the same structured input.

## Verify a change

The table is generated, not written here. `zig build verify_table -Dbase=<base>` reads the diff
and prints, for each changed area: the type check, the test steps that `tools/test_impact.zig`
selects, the test name filters found in the area's files, and the contract tests. Without
`-Dbase` it prints every area.

- Cheapest proof first: iterate with `zig build check` / `check{}` only (never run tests between
  intermediate edits or in every codemode call). Run the narrow `-Dfilter` tests of the changed
  area at most once after the final edit (skip test runs for docs/copy-only edits); default to
  `"No new tests needed"` unless protecting a silent-break invariant or real bug regression.
  to a tool text, a hint or a refusal in a server area runs them, also when the test is in
  another folder than the text: `-Dfilter="bench request: "` and
  `-Dfilter="the recorded scripts give the recorded text and calls"`. The program fails when
  one of its contract filters matches no test.
- A filter proves nothing without its count: read the summary for the test name and a nonzero
  pass count (zig-lang T1, T2).
- The table does not cover these yet:
  - docs: `zig build doc_check` when the diff touches `docs/` or a file that a doc cites;
  - drawn pixels or cells: the `ymir-ui` skill, sections 2 and 3;
  - code for Windows only (`builtin.os.tag`): `zig build check_windows`;
  - a build or gate program: `zig build test_tools -Dfilter=NAME`;
  - a test with a thread, a timer, or a child process:
    `zig build test_repeat -Dfilter=NAME -Dcount=N`.
- A new area or a new contract is a row of `AREAS` or `Contract` in `tools/verify_table.zig`,
  not a line in this skill.

## Review: refute first

Use this for policy, sandbox and trust reviews (the only reviews AGENTS.md requires). Read the
code and the brief; do not trust the author's reasoning.

- For each candidate finding, try to disprove it before you write it down. Name one concrete
  input and trace it through the code. Look for a guard upstream or downstream that already
  stops the path: an admission check, a refusal, a type that cannot hold the value.
- Disproved: drop it, or keep one line (input and the guard that stops it) so nobody
  finds it again. Proved: it has the input, the path, the effect, and a source line for each.
- Neither proved nor disproved: record it as `needs-validation`. Write the probe that would
  settle it (input, command, expected refusal). It has no severity and it does not block.
- A proved finding blocks only for a reason in AGENTS.md "A review blocks only on ...": an
  acceptance criterion that fails, a model-visible byte that differs, a policy failure (a
  denied read, write or run takes effect, or its data shows in a result), or a regression
  against main. Any other proved finding is a note with an owner.
- The report lists blockers, `needs-validation` items with their probes, and what you did not
  read. A source trace is not a runtime probe: say which one you did.

## Integrator

- Set a queue cut-off. Publish and freeze the ordered commit IDs before the first merge. Compare
  tips with the list before each merge; defer changes to the next queue, not the gate in flight.
- For a merge-only queue, check ancestry from the last accepted tip to the frozen tip. Compare
  commit IDs and parents with the submitted series. Check equal patches with different IDs
  against source lanes for cherry-picks. Reject unexplained copies or replaced parents;
  after the merge, confirm the exact frozen tip is an ancestor of the result.
- After overlapping merges, search the result for each affected declaration and binding. Check
  that only the intended implementations remain and run the named consumer on the merge.
- **List dropped work on every extraction.** Compare the source and extracted ranges by commit
  and diff hunk. Record each omission with its reason and disposition, including tests and
  evidence, or say none. Check that each source change is retained or listed before merging.

## Gate

- Before temp cleanup, copy failure logs, inputs safe to share, expected and actual outputs,
  and their diff to a durable run folder. Record commit, command and exit; reopen the copies
  there and match their hashes before releasing the scratch space. Exclude secrets.
- **Isolate mutable paths per lane.** Check that caches, outputs and temporary roots resolve
  to disjoint paths even on a shared source archive. Prune only the lane's own inactive cache
  as a whole; check for live jobs or open files first.
- **Check disk at build start.** Measure free space on the build volumes and the lane cache
  size after you get the build slot. Stop if free space is below the floor or cache size meets
  or exceeds the cap. Record both readings and recheck after cleanup.
