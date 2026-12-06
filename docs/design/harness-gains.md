# Which lane steps should stop asking the model?

**Decision record · 2026-12-04 · base `1e33976a`.** A turn saved means a provider response no longer needed for an accepted change, not a tool hidden from the UI. A 12-minute compile that the worker starts in one call is not 12 minutes of model savings. A scout that uses another model is not deterministic work.

**Build three small pilots first:** render the terminal response from the worker's accepted `done{}`; run exact, pinned criteria in a net instead of a reader worker; deliver already-named code at worker start. Together these target **31 of 614 responses**, **158,111 input + output tokens** and **4.02 estimated model minutes** across 17 finished lanes. That is a gross opportunity (1.82 rounds / 9,301 tokens / 0.24 min per sampled lane), not an observed speedup. Keep diagnosis, semantic review and conflict resolution with the model.

## Baseline: 17 completed workers, 614 provider responses

Rolling three-day creation window ending at MG launch (`1796358046424` ms), observed after launch. Selected completed workers by task, not the most expensive runs: implementation and failure repair, design, independent review, three repetitions of a narrow verifier and three integration jobs. Includes resumed work and a `done` worker that correctly reported **blocked**. It is a purposive sample, not a fleet frequency estimate: INT5 and INT6 alone account for 322 responses. Main's merge cycle is separate. The manifest below fixes the sample.

| Primary activity | Rounds | Round share | Input | Output | Cache reads | Model min¹ | Time share¹ | Gap min² |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Think / design | 2 | 0.3% | 19227 | 14050 | 126720 | 7.57 | 10.5% | 7.57 |
| Edit / commit | 26 | 4.2% | 48311 | 13234 | 2568321 | 3.00 | 4.2% | 23.28 |
| Read / explore | 15 | 2.4% | 113932 | 3018 | 91946 | 1.45 | 2.0% | 1.93 |
| Build / test wait | 1 | 0.2% | 5320 | 130 | 62080 | 0.08 | 0.1% | 9.37 |
| Poll / wait (inferred) | 21 | 3.4% | 42 | 3695 | 1665529 | 0.57 | 0.8% | 1.04 |
| Report / format answer | 35 | 5.7% | 90105 | 26434 | 2377977 | 6.45 | 8.9% | 6.94 |
| After tool error / refusal | 48 | 7.8% | 336196 | 13887 | 2756342 | 5.67 | 7.9% | 73.81 |
| Merge / rebase chores | 17 | 2.8% | 38 | 7601 | 998883 | 1.18 | 1.6% | 47.41 |
| Disk / cache chores | 1 | 0.2% | 6359 | 303 | 43264 | 0.18 | 0.3% | 9.06 |
| Coordination mail | 13 | 2.1% | 11171 | 9842 | 1124574 | 1.71 | 2.4% | 105.33 |
| Unresolved / mixed | 435 | 70.8% | 757328 | 225454 | 33321067 | 44.39 | 61.4% | 448.63 |
| **Total** | 614 | 100.0% | 1388029 | 317648 | 45136703 | 72.26 | 100.0% | 734.36 |
**Token accounting.** 1,388,029 input + 317,648 output = **1,705,677**. Cache reads (45,136,703) are shown separately, not priced as fresh prompt tokens. Per-response output reconciles to `runs.output` in every lane. `runs.input` agrees except in the three older integration jobs: e.g. INT6 reports 14,711,694 at run level versus 308 in the message input field. Do not distribute the run delta over turns. Cache writes are not exposed by this projection. All 17 `cost` values are zero; these are subscription lanes, not evidence of zero compute cost.

**Clocks.** ² Gap = assistant row `at` minus the immediately preceding message row's `at` (including custom notices). Sum = 734.36 min, versus 745.64 min summed `ended − created`. Neither measures inference. Effects can execute during streaming, before the assistant row is saved. One INT5 status mail spans a 3,503 s gap; attributing that to writing the mail would dominate the ranking.

¹ Model minutes are an **estimate, not provider telemetry**. For tool-free `stop` replies use the observed gap. For other replies use `min(gap_ms, output × median_ms_per_output_token)` by provider. Calibrate on the sample's tool-free stops after a tool result: Astra 36.07 ms/token (9 stops, range 24.95–62.30); Opus 9.29 (11, range 8.00–12.25). This avoids charging a gate's wall time to a poll. It can miss prefill, hidden reasoning, throttling and long first-token delays; final answers need not stream at tool-call speed. Do not use this estimate to compare model providers. Instrument request start/end and overlapping tool spans for the pilots.

**What one label means.** `query{from="messages",of=run}` exposes the outer tool (`codemode`), not its nested operations. `transcript{id=...}` for the workers refused both MG and main (mail #9339). We did not open the restricted stores another way. Use one primary label, not one count per nested tool:

1. A no-tool stop or a matching `reports.at` is a report/answer, not necessarily mere formatting. Next match outgoing `mail.at`, then timestamped Git effects (merge versus commit). Match in `[preceding message at, next message at]` surrounding a tool-using response; one match per event. Use branch reflog time, or first-parent commit time for removed integration branches, at second precision. These identify effects, not everything in the chunk.
2. Next use the previous tool result's error bit (**after** an error is measured; a same-cause retry is not proved). Then use explicit `long_running` test/`df` or `drifting (reread)` status. A lifecycle `failed` event and a nonzero test assertion are not themselves model retries. Where one turn has multiple signals the earlier rule wins. E.g. FL had a long test but its overlapping mail is not counted twice.
3. Infer a poll candidate only for an otherwise unmatched tool response with ≤250 output tokens whose entire row window falls inside one recorded gate step lasting ≥60 s (`gate{4,5,6}/steps.log`; INT4b used the original integrator's gate4). This is a **screen for observation**, not proof of polling. A brief naming the exact first reads supports an inferred first-turn read; the literal-only workers' other nonterminal unmatched calls are reads by task. In the two design lanes, unmatched ≥2,500-output replies are inferred design/drafting. Leave everything else unresolved. In particular, don't call a long gap a build, every integration turn a merge, or every output token of a design lane thinking.

**Coverage limit matters:** 435 rounds (70.8%) cannot be separated further from these views. The 48 post-error rounds carry 350,083 input + output tokens; that is not 48 preventable retries. Collect the refused field, typed cause, effect identity and next operation in the next pilot before proposing a general schema or retry hook. Authorization refusals must not be retried as transient faults. Likewise, only 26 timestamped commit/edit turns were identifiable; this is not evidence that little editing happened.

## Eight changes, ranked by observed work per sampled lane

Rank by *number of distinct candidate responses / 17*, not seconds spent compiling. Tie-break by implementation risk. Subsets do not overlap. “Per hit lane” is rounds / input + output tokens / estimated model min, averaged over lanes with that signal, **if** that entire response disappears. Net savings can be zero for mixed chunks or a packet that adds back the input. `S` = one local adapter or template; `M` = host state/receipt and restart tests; `L` = cross-owner publication and trust review. These are effort estimates, not measured build times.

| Rank / pilot | Sample rounds (per lane) | Per hit lane: rounds / tokens / min | Mechanism, build cost and scope |
|---|---:|---:|---|
| **1 · Build: render the accepted handoff** | 13 (0.76) | **1 / 2,957 / 0.23** | Worker host, S for rendering. In 13 non-literal lanes, an accepted report is followed by another provider response with no tool use. Render status, summary, gaps and evidence from the record. Keep the worker's substantive verdict; do not require a model to say it twice. |
| **2 · Build: replace literal-only reader workers** | 12 (0.71) | **4 / 28,166 / 0.24** | Net `bash` verifier + typed result, S. Three workers got essentially the same check (3, 4, 5 responses); two checked the same `68b9a6ec`. A pinned test can prove presence at that tip. It cannot judge the quality of the explanation. Keep semantic review separate. |
| **3 · Build: put named code in the start packet** | 6 (0.35) | **1 / 5,862 / 0.06** | Existing worker scout/brief builder, S. NW2, FL, NW1, PF, DG2 review and AV review start with named code or a known diff. Materialize bounded slices at the worker base instead of asking for a first read. First-turn intent is inferred, not a count of exact duplicate ranges. |
| 4 · Send machine status, not a status-writing task | 3 (0.18) | 1 / 2,168 / 0.08 | Workers + net `msg`, S–M. Mail #9305 (slot below floor), #8800 (clean integration and checks), #8779 (gate started). Send the known facts and route a decision to the owner; don't synthesize approval or suppress a question. |
| 5 · Prepare the clean merge / rebase path | 3 (0.18) | 1 / 918 / 0.14 | Codemode helper + integration net, M for off-main preparation; L for delegated publication. Two reflog fast-forwards (w7 fixes and AV review), plus two conflict-free INT6 tips in **one** response (`n=11`, mail #8800). No measured conflict-free rebase premium. Never rewrite a submitted tip or resolve a conflict automatically. |
| 6 · Park an owned job until it settles | 2 (0.12) | 2 / 397 / 0.06 | Net wait / job completion, M. Of 21 short in-gate candidates, count only INT6's two conformance candidates (`n=157,159`); the older parity/reference/payload pipeline is not today's gate. Don't extrapolate 10.5 polls per integrator. |
| 7 · Put disk admission and cleanup in the build slot | 1 (0.06) | 1 / 6,662 / 0.18 | Worker slot + cleanup receiver, M. PF `long_running (bash df -g / …)` is one identifiable disk response, not 9 min of model time. No additional round credit for cache deletions. |
| 8 · One fast-check recipe, one receipt set | 1 (0.06) | 1 / 5,450 / 0.08 | Codemode helper / net `check` + receipt adapter, M. NW1 has a named build-wait signal. Run check → fmt verification → brief-selected tests; populate the `done{}` checks list from executions. Credit no extra rounds for fields written inside a necessary report or checks already batched. |

**Why this order:** replacing three whole literal-check jobs is worth more input than suppressing 13 last replies. The last-reply pilot goes first on rounds and confidence. Start packets rank third on reach but have the weakest evidence of the three: if fewer than one in three removes a round, move status delivery ahead of them. The long merge pipeline may matter more on main; its user-facing turns are not in the worker denominator.

### Before/after checks (one lane per pilot)

Use the paired experiment contract below. For each pair record the delta for the **whole accepted lane**, not just the operation being moved.

1. Run the same pass, issues and blocked handoffs. A: `done{}` and final answer; B: display the recorded result without another model request. Compare last-reply counts, summary, gaps and proof links after reconnect. With missing/stale evidence do not report a verified pass. Do not discard a user question or a new finding because the last response was tool-free.
2. Re-run the NW1 literal criterion at a known-good SHA and a SHA with the wrong link. A: reader worker; B: pinned verifier only. Compare actual accept/block, checkout SHA and nested model calls (target zero). Missing typed result must block; a prose success did not fire NW1's verifier. Keep reader review for an ambiguous criterion.
3. Re-run FL's explicit `process.zig:5800–5870` + caller lookup, and one review with a pinned diff. A: brief names reads; B: pass the same bounded source and provenance on start. Compare first useful edit/verdict, initial and total input including packet, rereads, rounds and grade. Move base SHA: regenerate, never send stale source.
4. With a low-space build slot and a completed candidate check, compare a manual status mail with one host notification per state change. Record supervisor **and** worker replies. Re-deliver the event: no second request. A discretionary space release still waits for an owner.
5. Replay a clean pair, an overlapping pair, and a candidate with a moved base. Compare main plus worker turns, checked tree, fast-forward and close receipts. On conflict or stale approval pause; no unchecked main update. Keep the full gate after publication in both arms.
6. Give the same slow filtered job to A (manual wait/status) and B (park and emit one completion/failure). Include timeout, red and runner restart. Compare provider calls between launch and result; preserve exit, log and job ownership, with no replay of the build. Check whether the two short conformance calls really vanish.
7. A worker checks free disk and removes its cache by hand; B admits only above the floor and below the cache cap, archives logs, then removes only the ended worker's inactive cache. Compare `df`/cleanup turns, bytes and failed starts. Use a live sibling cache and a dirty worktree as negative controls. Never clean shared state to obtain a win.
8. Replay NW1's named red/green and a deliberately zero-match filter. A: check, fmt, tests and report assembled by the model; B: same commands, ordered once, with exit, test names/count, tip and run captured for the report. Stop on the first failure. Compare proof and end-to-end turns; a compile error is not an intended red and a cached or empty run is not a verified green.

### What to take from HK

Follow decision 187, not all seven lanes in `hooks-and-schemas.md`. **No full HK lane is a prerequisite for the first three pilots.** Render an already admitted report, not a new “verified” claim; use existing typed net results for the literal check; use existing worker scouts for the packet. If pilot 8 proves worthwhile, take only HK **1**'s report/receipt shape, **2**'s run/tip/command/test facts and **3**'s opt-in `done` admission. Auto-fill cannot upgrade worker prose to proof. Typed test claims only where the brief requires them. Later: the rest of 1–3, HK **4** (general tool/answer hooks), **5** (delegated mail/publication), **6** (plugin descriptors; veto only if owner-pinned), **7** (GUI projection). Merge policy remains advisory; no general hook bus, enforcement rollout or new tab follows from this sample.

## What to compare against

- **Claude Code hooks and permissions:** the harness can dispatch a command on a lifecycle event and evaluate allow/ask/deny rules without asking the model to restate policy. Command hooks can be deterministic; a prompt hook is not. In Ymir, put known effects behind the existing policy check; on refusal, stop. Do not auto-consent.
- **Auto-compact:** choosing *when* context needs compaction is host work. Producing a useful summary can still cost a model call. Count that call and cache invalidation. Prefer supplying the exact source slice once to compacting repeated reads later.
- **Todo and subagents:** the harness stores task state and starts an isolated worker; the model still chooses the plan and performs the delegated reasoning. Ymir's analogue is planner state plus workers. Let a net wait for a terminal result, not a second model checking a todo.
- **What the local evidence supports:** `.ymir/local/runs/analysis-1128/claude-cm-study.md` reconstructs P918: 34 outer calls, **19 responses**, 165.6 s. Sixteen responses included both REPL and Poll. Counting tool calls would mis-rank waits. The historical same-task Ymir result was 12 responses / 114 s; neither is a current controlled comparison, nor proof that hooks caused a difference.
- Checked the local `refs/` notes, not the web. `harness/` had no visible files. `workers-harness/00-design.md` describes restart, mail and claims owned by the host. `agent-tools/02-ymir-tooling-tokens.md` identifies repeated source reads and blocked todo calls in the older pi stack. `agent-pipeline/01-measure.md` separates 11.4 hours of delegate waits from model time. `context-mgmt/00-plan.md` records 12 compactions in 14 minutes with a bad threshold. These are reasons to test, **not** December Ymir or Claude Code baselines.

## The integration boundary

Main's `main-plan-1203.md` (under `.ymir/local/runs/`) records the rule change at lines 110–117: fast checks before publication, full gate **after** merge on the main SHA. Lines 123–126 contrast K22 (a real component union conflict) with clean K23 and PC integrations. Line 100 records 44 clean ended worktrees removed, seven dirty retained. Do not translate those ledger entries into 44 model turns.

Main's own estimate (mail #9339) is 4–6 model turns and 3–15 wall minutes per merge: prepare, fast-check and wait, publish/archive/close, optional ledger note, user reply. This is an owner estimate, not a traced saving. The current sample cannot put main tokens or provider minutes on it. In pilot 5 start the main meter *before fetch*, include the final user reply and compare the same clean and conflicted batches.

Split the flow: host fetches the frozen tips, constructs a candidate off main, runs check → format verification → named filtered tests, then presents the exact candidate. Main decides on a conflict, a failed check or publication. On approval compare-and-swap the expected main SHA; archive the run folder, close the right criterion and enqueue the gate on the published SHA exactly once. If main moved, invalidate proof. `docs/orchestration/integrate.md` already builds a batch but uses a pre-publication gate. `docs/orchestration/examples/lane-gate-merge.md` demonstrates typed status and a conditional fast-forward, not a general grant to update main. Do not deploy either unchanged as main's merge policy.

## Experiment contract

Fork the same brief and base into two isolated worktrees. Pin model, effort, tool catalog, test selection, limits and cache conditions. Use the old path in A; enable **one** mechanism in B. Alternate order, run at least three pairs per applicable lane kind, and record failed and blocked attempts, including supervisor and reviewer calls. Report paired differences in responses, input, cache read/write, output and provider-active ms; record tool, queue and wall ms separately. Where streaming overlaps tools, record the overlap rather than subtracting two inclusive clocks. Report counts of correct accepted tips, false passes and new escalations. Keep a change only if it reduces model work without losing proof or shifting calls to main.

`build.zig:312–336`: `bench_arm` prepares a real server arm; use the same grader for A and B. `codemode_bench` measures evaluator/process latency, not turns. Existing `net_measure` finds whole turns consisting of wait/log/status/repeat/green-merge calls; use it on owner-authorized session snapshots as a cross-check, not an automatic test of intent (a repeated read after an edit may be necessary). No build or behaviour change in this analysis.

## Replay the baseline

For new pilot runs, use the [one-call response table](round-table.md). It uses recorded operations
and measured request intervals rather than the historical proxies below.

Use the run IDs as stored, not directory mtimes. The label string is in ascending assistant-message `n` order (spaces group ten responses). `D` design, `E` edit, `R` read, `B` build wait, `P` poll candidate, `F` report, `X` after error, `G` Git merge, `K` disk, `M` mail, `?` unresolved. This preserves an assignment for every response, including those whose purpose the available data cannot establish.

| Lane | Run | Responses | Labels |
|---|---|---:|---|
| Literal criterion A | `yw_05f6ce3983eaa33e` | 4 | `RRFF` |
| HK design | `yw_23f99c9e66dcac77` | 19 | `??X???X?X? D?????EFF` |
| NW2 handoff fix | `yw_f1ca23ce6292b0ba` | 42 | `R?XXX??XX? X?X???X??X ?X?XX?E??? ?????X?X?X FF` |
| FL flaky test | `yw_806e5f31d9a0cf9d` | 28 | `R???XXX?X? X?????E?XM ???X??FF` |
| NW1 proof pilot | `yw_cae23aa7961efc83` | 35 | `R???XXR??? ?XBX?????? E?????M??X ???FF` |
| PF pool fix | `yw_50cf35d5354778bd` | 18 | `R?X????K?X ???E??FF` |
| Net design | `yw_962ecf9f992bb924` | 11 | `??R??X?DEF F` |
| Gallery fix | `yw_56ea8650a32f59a8` | 10 | `??????EFFF` |
| w7 gate repairs | `yw_a5a45895de628443` | 32 | `G????M???? ?????????? E???E????? FF` |
| DG2 review | `yw_d45ee459adcafad5` | 15 | `R????????? ???FF` |
| AV review | `yw_f884fe20ad1c6516` | 16 | `R??G?????? ???XFF` |
| Cleanup fix | `yw_91001ba3d26393a6` | 35 | `?????????? ?????????? ??E??F???? ??EEF` |
| INT6 integration | `yw_a07bbfaafc1dd4c7` | 150 | `??G???X??M ?????????? ???G????E? ????X????? X?????EM?X ?G???E??MX ????P????? ???M?PP??? ???P?????X PPP?P?P??? PPXPP??PPE PPP?X??P?? P????????? ???E?????? ????????FF` |
| INT5 integration | `yw_4bbe90d12d5e841c` | 172 | `??G????G?? ????????EG ?G?G?????? ???????G?? ?????????? ?????????? ?????????? ????????E? ????E????X ?M?X?????E ?E???????? ????EG???? ???XM?FG?? ?GG?G??EM? ?X?M?????? ???P?????E M?????XEG? FF` |
| INT4b gate recovery | `yw_25a6ab264307b544` | 19 | `?????X???? ????M??FF` |
| Literal criterion B | `yw_abad4ecd93786e07` | 5 | `RRRFF` |
| Literal criterion C | `yw_d08338695e2b76e8` | 3 | `RRF` |
For each ID, `query{from="runs",where={id=id},select={"task","model","input","output","cost","created","ended"}}` identifies the lane. Read `query{from="events",where={run=id},order="seq"}` and join `reports.at` and outgoing `mail.at` as described above. For usage, page `query{from="messages",of=id,order="n",where={n={gt=last_n}},limit=200,select={"n","at","role","tool","model","input","output","cache_read","error","stop"}}` until `more=false`. Retain the preceding row across page boundaries. Zip the labels to assistant rows only; sum the fields, then apply the clock rule. The 17 label lengths and output sums should match the run manifest and store. With native nested-call observations in a future arm, replace the proxies and keep the unknown bucket for mixed chunks. Don't train a policy on these inferred labels.
