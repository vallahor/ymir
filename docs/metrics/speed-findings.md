# Speed findings: model-session routes

## Paired measurements at cc90f886

**Runner launch blocked another client for 39.66 ms on Zig versus 7.80 ms on the reference.**
The idle control took 0.03 and 0.04 ms, respectively. All six launch pairs favored the reference.
In contrast, both binaries started the predicted test before the next request. No second test
thread is indicated. These are baseline comparisons, not before/after gains.

Measured on an Apple M4, macOS 26.6.2, arm64. Reference `a0301b53d`, Zig `cc90f886` (supplied
ReleaseFast artifact), pinned fake provider, fff library and rg. The Zig SHA-256 was
`2df24e95cfe5cb8265ba91a54457ddba8f54adff5b6cd5d9ac153f0824f2bfa3`. All five hashes matched
before each arm. Six pairs per numeric row, alternating Zig/reference then reference/Zig.
`pgrep -x zig` was empty before and after all 36 arms. No pair exceeded a one-minute load
change of 1. Private HOME, state, TMPDIR and a writable clone per arm; no real conversations.
Fixture tree `411130e97cdd4e7522346e09cf7a99c6575c2cc3` has 256 C files, 16 sparse hits,
10 text files of 64 lines, a sentinel and a one-second TAP runner. Tests used full mode.

Milliseconds, **min / median**. Ratio = Zig median / reference median; Δ = median of paired
Zig minus reference. Turn clocks span `turn/start` to successful completion; tool clocks match
wire start and completion by item ID. They overlap; do not add them. See the
[per-pair clocks](measurements.tsv). Warm means a repeat in the same runner.

| Rank and interval | Ref min / med | Zig min / med | Ratio | Δ ms |
|---|---:|---:|---:|---:|
| 1 Edit + test, same turn | 1358.37 / 1376.67 | 1266.52 / 1285.71 | 0.93 | −75.83 |
| 1 Claim after 500 ms | 588.73 / 599.60 | 583.64 / 612.06 | 1.02 | +1.12 |
| 1 Repeat, no edit | 1133.93 / 1140.07 | 117.22 / 130.55 | 0.11 | −1009.00 |
| 1 Changed input, discard | 1176.55 / 1188.18 | 1202.12 / 1212.51 | 1.02 | +32.85 |
| 2 Scout definition + body | Not measured¹ | — | — | — |
| 3 Scout sparse occurrence | Not measured² | — | — | — |
| 4 Clean report, first tool | 38.38 / 46.98 | 41.47 / 47.46 | 1.01 | −1.92 |
| 4 Clean report, repeat tool | 6.65 / 8.15 | 7.68 / 10.75 | 1.32 | +2.31 |
| 4 Change via bash, turn | 189.93 / 205.00 | 181.46 / 222.34 | 1.08 | +20.96 |
| 4 Dirty report, first tool | 7.07 / 8.60 | 7.56 / 11.38 | 1.32 | +2.45 |
| 4 Dirty report, repeat tool | 7.02 / 8.05 | 7.33 / 11.33 | 1.41 | +3.20 |
| 5 Create, with second client | 6.99 / 7.83 | 33.81 / 39.68 | 5.07 | +32.09 |
| 5 Queued session/read | 52.87 / 54.15 | 74.63 / 86.39 | 1.60 | +24.04 |
| 5 Second client, idle | 0.03 / 0.04 | 0.02 / 0.03 | 0.73 | −0.01 |
| 5 Second client, during create | 6.97 / 7.80 | 33.78 / 39.66 | 5.09 | +32.09 |
| 5 First prompt, completed | 16.23 / 17.73 | 2.15 / 2.69 | 0.15 | −15.07 |
| 5 Next prompt, completed | 1.78 / 2.08 | 1.27 / 1.69 | 0.81 | −0.37 |
| 5 Worker launch | Not measured³ | — | — | — |

1. No pair: the reference's partial-result hint differs from Zig's. At `src/harness/` in the
   reference, `scout_render.odin:399` emits `tools.read%!(MISSING CLOSE BRACE)ath=`; Zig emits
   `tools.read{path=` (`server/src/scout/render.zig:335-339`). Keep the correct Zig text.
2. Both returned the same ordered hits and pagination after masking the generated recall ID.
   Neither labelled the responding backend in the wire result. No backend-attributed timing.
3. On the named worker control the reference returned error −32004, capability `workers/start`.
   A Zig admission or completed worker is not a pair with that refusal.

**What the intervals establish.** The cold create replies were read *after* the second client's
initialize returned. The create and concurrent-client intervals are not independent. Both
clients paid a synchronous prefix, not the whole time to runner readiness. Reference
`src/host/runner.odin:90-119` starts a scheduler and child; `src/worker_host/scheduler.odin`
starts the scheduler on a thread (1194 onward). Zig `server/src/host/runners.zig:187-209` opens
the project's scheduler and starts the child on the host loop. `host/workers.zig:172-253`
opens storage, sets up the scheduler and runs recovery there. This explains why another client
waits; these clocks cannot apportion the 32 ms among those steps. Runner construction also
calls the tooling census (`runner/process.zig:1405-1410`), unlike reference first-use refresh
(`src/agent_core/tooling.odin:61-66`). Do not credit the entire read delay to that census.

The TAP child stamps confirm overlap on both arms and a new run after invalidation. The repeat
without an edit reran the reference child; Zig reused the result. The claim delta changed sign
across pairs. Zig also computes a reuse stamp (`codemode/agent_tool.zig:557-564`); its share of
the discard delta was not isolated. The first control used an invalid runner format; none of
those clocks count. All reported test turns required one parsed pass.

The report item was **git_state**, not the six-command fallback described by the earlier
inventory. `server/src/codemode/helpers.zig:6462-6466` dispatches it to the host tool. Zig
`codemode/git_report.zig:434-449` already starts log and both diffs alongside porcelain v2
status, like reference `src/git/state.odin:95-121`. The dirty rows follow the clean rows in
the same process. The remaining few milliseconds are not evidence for another report thread.
No per-spawn, private-index walk, launch phase or parse phase breakdown was obtained.

No server change, third arm or speedup claim. Instrument the cold scheduler open and child start
separately before moving either off the host loop. Per-arm load, resource and hash receipts
and the scoped driver are indexed in run `yw_731eda9a446335dc`'s handoff.

## Inventory at 58617d93

**Measure the test wait and Scout first. Do not add a thread yet.** In the completed Zig task,
individual test subprocess calls occupied 14.20 s and 18.71 s; two nested Scout calls occupied
1.66 s and 2.02 s. Those are useful targets, not potential speedups to add together. A caller
waiting immediately for a new thread still waits. A second thread does not shorten a test.

Source audit: [109 mechanisms with both source sites](speed-inventory.md). At this pin, 67 are
present, 17 partial, 14 missing and 11 not applicable. In particular the two formerly missing
file/definitions caches, foreground shell reuse, speculative tests, event sequence fast path,
guide-off guard and model refusal memory are not new optimizations to implement. The counts
are of named mechanisms, not a completion percentage. The ruling in the main checkout is
`docs/lessons/decisions/server-is-100-only-with-the-reference-optimizations-ported.md`:
passing output and speed checks is insufficient; port the reference optimizations and keep I/O
equal. The thread ruling is
`docs/lessons/decisions/no-threads-as-the-reference-has-them-zig-uses-io-a-thread-on.md`.
Match the job, ownership and measured benefit, not the reference's idle thread count.

**Inventory status at 58617d93:** no timing runs in that lane. Main deferred the paired ReleaseFast
measurements until other work ends. No speed change, before/after claim or new thread.
The earlier `perf-zig-vs-ref.md` had zero accepted timing samples and different binaries.
The older `analysis-1128/server-remaining.md` catalogs missing assertions, not measured costs;
its H152 is a useful byte-equivalence test for parallel Scout loads (line 272).

## Existing evidence at the requested base

Source: `~/.cache/ymir-gate/agent-bench-v2/b58617d93-20261129T005219Z-v2-{z2,r1}/log/`.
These are the **existing** driver, stats and wire logs, not a new provider session. z1 has
no task rows. z2 completed one 239 s task, r1 timed out on acceptance at 300 s and has no
matching task trace. z2 start/end one-minute loads were 3.81 and 7.07; build occupancy at each
call is unknown. The following are observations within one task, not independent replicates.

From z2 `s_bench-stats.jsonl`, milliseconds, displayed at stored precision. Request `n` has
that request's TTFB, stream, post and build. **Tool and rest are the previous round's gap**:
`after_ms = tool_ms + ymir_ms` (`telemetry.zig:427-456`, paths below `server/src/`). The
first frame splits TTFB from stream; post is end of transport to call end, **not** provider
generation. The provider interval includes network/stream consumption; not pure provider CPU.

| Request n | TTFB | Stream | Post | Prior tool | Prior rest | Build |
|---:|---:|---:|---:|---:|---:|---:|
| 0 | 1523.5 | 34148.7 | 16575.1 | — | — | 64.9 |
| 1 | 1014.4 | 852.5 | 14.5 | 34197.5 | 392.5 | 13.0 |
| 2 | 1214.2 | 2717.8 | 2290.5 | 264.6 | 193.5 | 2.9 |
| 3 | 1167.7 | 1677.2 | 1.6 | 205.7 | 167.9 | 2.8 |
| 4 | 1119.7 | 9537.5 | 20.6 | 220.2 | 154.5 | 3.6 |
| 5 | 985.0 | 8828.2 | 15.1 | 176.2 | 128.9 | 3.6 |
| 6 | 1105.5 | 17440.2 | 974.6 | 180.1 | 134.9 | 3.6 |
| 7 | 1285.8 | 15813.0 | 949.3 | 330.9 | 247.3 | 13.7 |
| 8 | 1309.1 | 25311.0 | 109.9 | 516.0 | 811.7 | 12.6 |
| 9 | 1285.1 | 403.9 | 391.3 | 411.6 | 695.1 | 6.5 |
| 10 | 1226.7 | 2435.6 | 14859.6 | 252.8 | 212.4 | 6.2 |
| 11 | 1336.8 | 1402.3 | 18980.2 | 126.1 | 663.4 | 29.4 |
| 12 | 5883.3 | 22.5 | 29.8 | 219.3 | 434.9 | 16.2 |

Across these different requests, TTFB + stream totals 141.05 s. Build totals 179.0 ms;
prepare alone totals 2.7 ms. Prior tool totals 37.10 s and prior rest 4.24 s. Prior tool
min/median = 126.1/236.5 ms (12 gaps). Do **not** call these per-route min/medians. In
particular, 34.20 s of prior tool in row 1 is not a 34 s Scout parse: the nested Scout wire
interval was 1.655 s and the enclosing streamed script interval was 50.221 s. Record both
clocks on replay. `post_ms` was 14.86 s and 18.98 s in rows 10 and 11. The tests below ran
inside streamed calls; adding wire, post and tool intervals double counts real time.

Match `item.started` and `item.completed` by item ID in `s_bench.jsonl`, not adjacent lines.
Resolution is milliseconds; a zero means both events had the same stamp. Calls are numbered
from 1 in wire order. This attributes the operation but not individual functions within it.

| Outer call | Nested observation (ms) | Consequence |
|---|---|---|
| 1, 3 | Scout 1655, 2016 | Prioritize scan phases, not a blanket change to dispatch. |
| 2, 4–6 | Reads 1–6; grep 0–13 | Warm reads are not a demonstrated seconds-scale problem. |
| 7 | Grep 963, `result.search=rg` | Not evidence against the built-in matcher. |
| 3, 4 | Walk grep (`search=odin`) 2, 0 | Keep a separate large fallback workload. |
| 8 to 10 | Check 942, 0, 390 | Require a real diagnostic/clean result before counting a sample. |
| 11, 12 | `bash` within tests flow 14198, 18714 | Time actual start, claim and residual wait. |

The independent z2 acceptance trace (`s_accept.jsonl`) had a nested check of 2958 ms and
a test bash of 14675 ms; its outer script lasted 50650 ms. z2 smoke and r1 smoke are each
one different call: build 3.3/179.4 ms, prepare 0.2/174.4 ms, TTFB 1709.0/1287.0 ms
(Zig/reference). Neither that pair nor the reference acceptance timeout is a startup benchmark.

Session persistence: **105 distinct sequenced events** observed in z2's task turn: 51 starts
and 51 completions of items, one queue update and the turn start/end. This is evidence of
publication frequency, not total SQL statements, fsyncs or milliseconds. `runner/runner.zig`
lines 1488-1510 bypass storage for ephemeral events; `session/session.zig:209-252` commits
event + possible item image, caches last_seq and reuses encoded bytes. Transcript row writes
are separate (`agent/agent.zig:1208-1225`). There is no per-commit clock in these wire rows.

## Ranked next comparisons

Order is priority to **measure**, based on exposure in the task, available overlap and risk.
A range ending at the full duration is a ceiling, not a prediction that the work disappears.
A lane is one independently reviewable implementation slice, not a time unit. Source and pin
for each G/H/P ID are in the companion inventory. No entry has a measured Zig gain yet.

| Rank | Candidate | Conditional gain or basis | Lanes | Risk |
|---:|---|---|---:|---|
| 1 | Claim the existing test job (G22) | 0 to useful overlap, not 14–19 s by default | 1 | M |
| 2 | Scout load and parse jobs (G08/G07) | Part of two 1.7–2.0 s calls; phase unknown | 2 | H |
| 3 | Sparse Scout occurrence scan (G23) | Skip non-hit lines; 0 on all-miss files today | 1 | L |
| 4 | Private status index and Git report (G04/G05) | Fewer Git starts and status walks | 2 | M |
| 5 | Launch job; defer tooling census (H30/H21) | Hide startup from other clients | 2–3 | H |
| 6 | Built-in whole-file grep, then workers (G03/G09) | Large fallback only; see below | 2 | M |
| 7 | Stream and final text (G26/H36/H26) | Fewer per-delta copies, scans and wakes | 2 | H |
| 8 | Transfer slot-owned results (H32/G13/G27) | One result copy avoided per nested call | 2 | H |
| 9 | Ordinary-script prefetch (G10) | Hide independent read latency until first effect | 1 | M |
| 10 | Nav budget and LSP sync (G06/G11/G24) | Avoid redundant parse, sync or read | 2 | M |
| 11 | DB publication as a job | Bound by commit service time, unknown; keep durable order | 2 | H |
| 12 | Prompt/skill work (H04/H35/G17/H28) | Fewer scans and allocations | 2 | M |
| 13 | Worker/scheduler indexes (H12/H14/H31) | Fewer list scans and shifts | 2 | M |
| 14 | Cold-path caches (G18/G19/G25/H33) | Fewer cold loads; no warm evidence | 3–4 | M |

Ranks 3 to 5 have source evidence but no isolated sample. Rank 6 falls below them because
the slow observed grep used rg, not the built-in walk. H12 (rank 13) indexes open tools,
not workers. Check that G13/G27 slots are active on the public route before timing them.

H07 is an outstanding cumulative receive bound, not a speed lane; MCP is excluded here.
H26 concerns optional model/client-visible data: do not remove highlights to win a benchmark.
H04 changes prompt eligibility; do not add an isolated cache or change prompt bytes in this lane.

1. **Tests:** `agent_core/spec_tests.odin:82-106` clones edits and starts one thread after the
   script. The reference attributes about 130 ms to launch work on a large tree, not to the
   entire test. Zig starts the job too (`codemode/agent_tool.zig:446-462`); claim is at
   `codemode/helpers.zig:3580`. A same-script edit then test cannot benefit from a prediction
   made at that script's end. Check eligibility, key, invalidation, start time and actual claim.
   If both arms already hit, keep the job and retire this candidate. Never reuse a stale pass.
2. **Scout:** `harness/scout_query_prefetch.odin:13-24,88-151,198-245` loads eligible batches,
   charges bytes in order, and parses ahead within query segments. Some installed grammar
   parses serialize on a lock. Zig collects inline (`scout/query.zig:849-933`). Separate file
   read, generated-file filtering, parser, LSP, render and join before estimating overlap.
3. **Sparse matches:** `harness/scout_query_lines.odin:14-31` jumps to the next literal hit,
   counts skipped newlines and advances to the next line. Empty/CR/LF patterns take the slow
   path. Zig rejects nonmatching files but scans each line of every matching file. The change
   is small only if sparse hits dominate; no sample isolates this loop. Compare exact CRLF,
   empty-last-line, multiple hits in one line, pagination and byte limits before timing it.
4. **Git:** `harness/structured.odin:104-175` keeps a private status index; `git/state.odin`
   lines 95-121 combine branch/status information and overlap independent diff/log work. Zig
   builds six serial Git invocations for the simple report, before optional flags or harness
   change detection (`codemode/helpers.zig:6030-6085`). Reference source says plain status
   cost about 40 ms on its checkout, not that a warm Zig hit saves 40 ms. Do not alter the
   user's index. Measure cold creation and repeated fresh/dirty status separately.
5. **Start:** `host/runner.odin:90-119,237-249` ensures workers, starts a child, arms receive
   and holds requests until ready. `worker_host/scheduler.odin:316-317,1010-1024` separates
   checkout prep from child launch. `agent_core/tooling.odin:61-66,88-91` lists files on
   first request rather than during runner construction. Moving the list alone may just shift
   expense from open to first prompt. Measure both boundaries and a second client's latency.

Fallback estimate for rank 6: reference design ledger G03/G09 reports literal 448 → 347 ms,
regex 1530 → 312 ms, **combined walk changes**, not the independent effect of threading or a
Zig A/B. Rank 9 has historical reference evidence of 7% less wall for 10% more CPU, 50/77
predictions taken. Do not apply either multiplier to this task or to indexed grep.

## Whole jobs and who actually waits

* **Connect to the agent/provider.** Reference `agent_core/agent_core.odin:1454-1462` starts the
  turn thread. Zig already spawns the turn task (`agent/agent.zig:1328`); DNS, connect and
  interruptible waits are distinct (`providers/transport.zig:5-31`). The turn needs the reply;
  the host loop does not. Task TTFB 0.985–5.883 s is not socket-connect time. Another thread
  has no expected serial gain. Compare warm and cold fake sockets if investigating reconnects.
* **Launch runner / worker.** `host/runners.zig:187-209,1372-1384` opens project workers,
  opens the log/socket and starts a child from the host loop. `host/workers.zig:938-989` does
  pin/options/child start there for a pending worker. `process/child_posix.zig:168-181,254-270`
  waits on the exec-report pipe. Runner initialization after exec is in the child; checkout
  prep is already off-loop (`workers/prep.zig:237-265`). No pin-matched blocking span in logs.
  Older `p0.md:51-59` reports Zig start-to-ready medians 2.55/3.53 ms, **not** loop occupancy.
  Test one named launch job at a time: own argv/env, pinned file and fds; return pid/fds or
  failure once. Only the loop registers watches and accepts the slot generation. First client
  still waits; independent client can recover at most the overlap with the synchronous prefix.
* **Tooling scan.** `runner/process.zig:1398-1405` calls the census during wiring, before the
  prompt. `runner/session_catalog.zig:443-465` caches the result. Duration not in task stats.
  One job can own a root handle and extension set and return it once before first use. First
  avoid work for runners that receive no prompt; then measure ready-to-first-prompt as well.
* **Tests/check.** See ranks 1 and 9. Foreground checks in the bench waited 0–942 ms; the
  acceptance check waited 2958 ms. A required result gates the turn, not the host. A single
  outstanding test job should own the admitted command, worktree stamp and output, return on
  claim, cancel on change. No competing duplicate build. Expected savings = the earlier start
  time actually used, capped by test time; zero for a miss, less than zero for wasted work.
* **Scout/grep.** A top-level Scout already gets a concurrent batch job (`agent/agent.zig`
  lines 3847-3866). A nested script must still receive its packet; the 1655/2016 ms samples
  are nested, not time spent freezing the host. Isolate the scan as the owner; offer one or
  two named read/parse jobs with private arenas, source ordinals and one ordered join. No
  shared parse/byte counters on workers. Wire timestamps cannot tell how much is parallel.
* **DB writer.** The 105 sequenced publications count events seen on the wire,
  not SQL transactions or their duration. The runner must wait for commit before it acknowledges
  a durable write. An ordered writer job might unblock independent input, not the same reply.
  Do not move a borrowed SQLite handle, add per-event threads or batch across durability fences.

For each proposed move, first time the original job while an independent client sends the same
small request. Compare that latency, the requesting turn, CPU and output on reference, Zig
before and Zig after. A shorter submit time with a longer join is not a gain. No step proposes
using all cores, replacing an existing job solely to change its API, or adding up nested times.
