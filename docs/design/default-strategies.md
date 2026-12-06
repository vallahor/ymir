# Default strategies per task kind

Design for main `d6aed4a8a` (int/1203-w8). Status: proposal. No code changes with this document.

A start without a strategy gets the default strategy of its task kind. A newcomer and a model never choose
one. A strategy is a net that orchestrates models: which model and effort per step, the checks, the proof,
the review, the retries, the fallback, the cleanup and the end notice. User goal: lesson 197 ("Default
strategies per task kind"). Related decisions: lessons 173 (nets combine with workers), 174 (default
strategies ship native in the binary), 175 (one actor tree), 176 (one API for actors and nets), 192 (worker
models), 194 (workers are ephemeral), 196 (nets through the workers API) and
[main merges on fast checks](../lessons/decisions/main-merges-on-fast-checks-gate-runs-after.md).

A worker is a model run or a net run under one API (`start{net = TEXT}` or `start{net_strategy = NAME}`),
with strategies baked native in the binary and overridden by `project.db` rows or plugins (session > `project.db` > plugin > baked;
see `docs/workers.md`). This design builds on that and does not change it.

## 1. What the data shows

Source: the project db of this tree, table `run` (1626 rows, 2026-11-20 to 2026-12-04), tables `event` and
`mail`, and the supervisor log `.ymir/local/runs/main-plan-1203.md` of the main checkout. Queries use
`json_extract(data, ...)` on `run.data`.

| Fact | Number | Consequence for the design |
|---|---|---|
| Run states | 1437 done, 150 cancelled, 32 failed, 7 running | Most work ends; the cost is in supervision, not in failures. |
| Who cancelled | 109 by main, 15 "parent ended", 26 by other runs | Main cancels by hand: restarts on another model, stale lanes. A strategy must own the restart. |
| Failure causes (`reason`) | 30 `provider`, 2 `start` | Quota, credits, content flags and transport errors, not code errors. |
| Provider errors | 429 rate or quota 8, 429 credits 3, ChatGPT sharing limit 2, content "flagged for possible cybersecurity risk" 7, thinking `signature` 400 4, curl 52/56 4 | Quota needs a fallback route. A cross-provider resume of the same run fails (`signature` 400). |
| Turns of done runs | mean 79, 135 runs over 150 turns, max 2211 | A turn budget and a drift steer belong in the strategy. |
| Drift signals | reread 93, external 53, idle 22, off_brief 7 (175 runs) | The signal exists; only 5 `steer` mails went out. |
| Runs named as reviews | 168 done, mean 19 turns, 7.1 min active | A review is short: a cheap step to add when the diff is risky. |
| Runs named as merges or gates | 72 done, mean 103 min | Integration is the long, serial part. |
| Model changes by main | 72 `model` events | Every quota switch was manual. |
| Cost column | 0 in every row | Subscription routes report no price. Measure tokens until cost is known. |
| Neon turn counter | mean 0 turns for 28 done Neon runs | The turn count of `antigravity/*` is not recorded: a measurement gap. |

The supervisor log adds the failures that a strategy must catch without main:

- A lane deleted tests and the gate passed because the tests were gone (`main-plan-1203.md:81`). The
  risk classifier already flags a deleted test (`server/src/workers/risk_review.zig:167-209`), but the
  setting `review_risky` is off by default (`server/src/settings/table.zig:452-458`).
- Merged lanes without proof: "criterion 1 not live" (`main-plan-1203.md:135`), "no red-before proof"
  (`main-plan-1203.md:198`), a lane that ended with issues (`main-plan-1203.md:145`), a merge dropped after
  integration (`main-plan-1203.md:197`).
- Quota ends: Claude (`main-plan-1203.md:148`), Astra (`main-plan-1203.md:204`), Fable credits
  (`main-plan-1203.md:134`). Main committed WIP and started a new run on another model each time.
- Cross-provider problems: `worker{model=}` refused a model that `start{}` accepted (`main-plan-1203.md:148`);
  0 model turns after a model switch on a live run (`main-plan-1203.md:169`); Neon 0 turns in 456 s and the
  thinking signature 400 after a cross-provider resume (`main-plan-1203.md:204`); Astra HTTP 400 three times
  (`main-plan-1203.md:167`).
- Stalls without a model at fault: the Mac slept 5 h (`main-plan-1203.md:169`); a whole-file read hung
  26-31 min (`main-plan-1203.md:168`); a gate never ran (exit 127) and nobody saw it for hours
  (`main-plan-1203.md:115`); disk fell to 6 GiB (`main-plan-1203.md:120`).
- Main steered rereads by hand (`main-plan-1203.md:124`).
- The model rule changed six times in two weeks: Astra default (lesson file
  `worker-default-model-is-astra-6-2-medium-trial.md`), Opus and Neon split (lesson 160), Neon allowed
  (lesson 181), Astra and Neon (lesson 188), Astra high for decisions (`main-plan-1203.md:149`), Opus 5.5 or
  Neon, never Sonnet (lesson 192). **The route of a step must be data, not code.**

## 2. What exists at the base

| Part | Current behavior | Gap for default strategies |
|---|---|---|
| Start arguments | `StartArgs` has task, name, step, of, policy, model, effort, worktree, group, scout, scout_skip, lessons, metadata, agent (`server/src/workers/tools.zig:1133-1149`). | No task kind. NS adds `net` and `strategy`. |
| Declared role | `Role` worker, supervisor, oracle; `Specialty` general, implementation, review, exploration (`server/src/workers/run.zig:562-565`). Data only, grants nothing. | Specialty is close to a kind but too coarse (no fix, design, docs, integrate). |
| Group policy | `run.Strategy` is `one_for_all` or `rest_for_one` (`server/src/workers/run.zig:374-382`); `group_fallout` cancels the members (`server/src/workers/actor.zig:1270-1291`). Default `one_for_all` (`server/src/workers/tools.zig:1191-1199`). | This is a supervision policy of a group, not an orchestration strategy. A strategy sets it for its fan-outs. This document calls it "group policy". |
| Restarts | A transient run restarts at most `restart_max = 2` per window (`server/src/workers/actor.zig:123,1050-1064`). Retry delays: login and overload 30 s, 120 s; connection 10 s, 60 s; start 5 s, 30 s; quota never (`server/src/workers/run.zig:461-481`). | Quota and content flags end the run. Nobody picks another route. |
| Failover | `try_failover` rotates model and effort on login or quota only (`server/src/workers/scheduler.zig:1769-1777`). `Options.failover` is null unless set (`server/src/workers/scheduler.zig:197-199`); only tests set it (`server/src/workers/scheduler.zig:3708,3786`). | Not live in the host. And a cross-provider resume of one run fails on thinking signatures. |
| End causes | `EndCause` none, done, login, connection, overload, context_limit, start, tool, crash, cancelled, host_restart, provider, quota, other, limit, step_limit (`server/src/workers/run.zig:42-72`). | Typed; a strategy can route on it. Content flags fall into `provider`. |
| Drift | Level 2 sends one urgent "[ymir focus]" mail to the parent (`server/src/workers/actor.zig:466-476`, `server/src/workers/scheduler.zig:1310-1329`). | Level 1 does nothing. The steer is main's work. |
| Red and green | Verdicts `verified`, `not_red_at_base`, `not_green_at_head`, `could_not_run` (`server/src/workers/red_green.zig:12-20`). | A report with no verified pair can still pass. |
| Risk review | Classifies security, schema, settings, deleted tests, gate files and size over 400 lines or 20 files (`server/src/workers/risk_review.zig:25-28,167-209`). Runs only with `review_risky` on (`server/src/workers/risk_review.zig:1-6`); default off. | The trigger exists; no strategy turns it on. |
| Settings | Layers default, global, project_shared, project, session (`server/src/settings/table.zig:9-31`). Keys are an enum (`server/src/settings/table.zig:210-254`). `checks` and `gate` are project settings (`server/src/settings/table.zig:441-446`). | No key maps a kind to a strategy. |
| Net handlers | `Handler` bash, check, worker, msg, ask_user, wait, timer, lua (`server/src/nets/handlers.zig:32`). `WorkerArgs` has task, model, scout, scout_skip (`server/src/nets/handlers.zig:132-140`). | No effort: a net cannot say "high for review". |
| Net blocks | Every guard and block runs through the Lua evaluator (`server/src/nets/engine.zig:542-556`). | Lesson 174 needs native Zig transitions for baked strategies. |
| Built-in nets | `docs/orchestration/lane.md` and `docs/orchestration/integrate.md`, tested in `server/src/nets/builtin_nets_test.zig:335-973`. | Markdown with Lua: examples, not baked defaults. The lane resume starts a new task (`docs/orchestration/lane.md`, `resume_work`); integrate gates before the merge, against the current decision. |
| Planner | Steps have title, brief, notes, skills, criteria, needs, uses; at most 8 steps and 8 criteria (`server/src/workers/planner.zig:16-17,63-76`). | No kind on a step. |
| Cleanup | The host cleanup receiver `serve_cleanup` (`server/src/host/workers.zig:926`). | Main runs it by hand after a merge (`main-plan-1203.md:197`). |

## 3. Task kinds

### 3.1 The closed set

```zig
/// What a start asks for. It picks the default strategy; it grants nothing.
pub const TaskKind = enum { code, fix, review, investigate, design, docs, integrate };
```

| Kind | Meaning | Writes | Typical brief |
|---|---|---|---|
| `code` | New behavior or a change of code. | Its worktree | "Add X to Y; tests for each rule." |
| `fix` | A defect with a reproduction. | Its worktree | "X fails when Y; make the named test go red, then green." |
| `review` | A judgment on an exact diff or tip. | Nothing | "Review tip T against brief B." |
| `investigate` | A question: audit, triage, measurement, profiling. | Nothing, or only its run folder | "Why does X stall? Bounded finding." |
| `design` | A document that a lane plan follows. | Docs in its worktree | "Write docs/design/X.md and a lane plan." |
| `docs` | User or developer documentation. | Docs in its worktree | "Update docs/X.md for Y." |
| `integrate` | Merge verified tips, publish, gate. | The integration clone | "Merge tips A, B; fast checks; publish after approval." |

Seven kinds cover the 1626 runs: reviews, merges, gates, audits, designs, docs and fixes by name, and the
rest are code lanes. Security is not a kind: it is a risk class of a diff (section 4.3), so a security
change gets a review in any kind. Gate is not a kind: it is the last part of `integrate`.

### 3.2 How `start{}` gets the kind

Choice: **an explicit `kind=` field and a fixed default. No inference from the task text.**

1. `start{kind="fix", ...}`: the kind enters as a string and becomes `TaskKind` with one
   `std.meta.stringToEnum` at the edge. An unknown name is refused, and the refusal lists the seven names.
2. A plan step has a `kind` field (planner `Step`, `server/src/workers/planner.zig:63-76`).
   `start{step=N}` takes the step's kind when the start gives none.
3. Without either, the kind comes from typed fields that the start already has: `agent="reviewer"` or
   `metadata.specialty="review"` gives `review`; `worktree=false` or `specialty="exploration"` gives
   `investigate`.
4. Else `code`.

Why explicit and a default:

- The caller already knows the kind; it writes the brief. One enum field costs no turn.
- Text inference matches strings, which lesson 140 forbids. A wrong guess is silent, and it makes the
  measurement of section 7 noisy, because the same task can land in two kinds.
- A model call to classify costs a turn per start and hides cost from the caller.
- The default `code` is the kind of most runs, and its simple variant is close to today's behavior.

## 4. The default strategy of each kind

### 4.1 Model routes

A strategy step names a **role**, not a model. The host resolves the role through the setting
`worker_routes` (section 6.2) into an ordered list of `provider/model@effort`. The baked values are the
current user rule (lesson 192: Opus 5.5 or Neon, medium for code, high for review, design and security,
never Sonnet; lessons 160 and 188: Neon is slow, keep merges and time-critical steps off it).

| Role | Use | Baked route, first to last |
|---|---|---|
| `exec` | Code, fix, docs, rework | `claude-subscription/claude-opus-5-5@medium`, `antigravity/gemini-4-neon@medium` |
| `think` | Review, design, security, investigation synthesis | `claude-subscription/claude-opus-5-5@high`, `antigravity/gemini-4-neon@high` |
| `urgent` | Integration and fix lanes for a red gate | `claude-subscription/claude-opus-5-5@medium`; no Neon; else wait for the reset |

A new user rule changes the setting, not the binary. When the Astra quota returns, the user puts
`openai-chatgpt/gpt-6.2-astra@high` first in `think` again
([critical reviews](../lessons/decisions/critical-reviews-run-on-openai-chatgpt-gpt-6-2-astra-effort-h.md)).
A route that names a Sonnet model is refused when the setting is written (lesson 192).

### 4.2 Shared parts

Every baked strategy has these parts. The tables in 4.4 say only where a kind differs.

| Part | Behavior | Owner |
|---|---|---|
| Start | Starts the worker on the first route of its role, with `effort`. Records `(instance, step, attempt, run)` before the start (operation ID, `server/src/nets/handlers.zig:596-644`). | Strategy |
| Inner retry | Login, overload, connection and start errors retry inside the run, as today (`server/src/workers/run.zig:461-481`). The strategy waits for that to end. | Scheduler |
| Route fallback | On end cause `quota` or `login` after the inner retries, or `provider` with a content flag: commit the WIP on the lane branch (`git commit -m "WIP: ..."` in the worktree, through the bash handler), then start a **new run** on the next route with the branch as base and the old run's answer as handoff. Never resume the same run on another provider (4 `signature` 400 errors). Never switch a live run's model (`main-plan-1203.md:169`). Same-provider credential rotation stays in the runner's pool rotator. When the list is spent: a timer to the reset time from the error, at most 3 waits, then `blocked` with cause `quota_exhausted`. | Strategy |
| Drift steer | Level 1: one `steer` mail to the worker. It names the open criterion and its next check, or asks for a bounded finding in a read-only run. Level 2: today's urgent notice to the parent (`server/src/workers/scheduler.zig:1310-1329`). No cancel on drift. | Strategy, then main |
| Stall | No progress event for `idle_alarm_min` minutes (default 20, `server/src/settings/table.zig:258`): the strategy reads the run's activity and the build slots, then tells main once with the facts. A host sleep counts as stall time, not as a worker fault. | Strategy, then main |
| Budget | Turn budget per kind (4.4). At 100 %: one steer "finish or report blocked". At 150 %: `blocked` with cause `budget`. | Strategy |
| Cleanup | After the result reaches the parent and the branch is merged or the run wrote no commit: copy the run folder to `.ymir/local/runs/<run>/`, delete the project's build caches in the worktree (ymir: `.zig-cache`, `zig-out`, `zig-pkg`), call the host cleanup receiver (`server/src/host/workers.zig:926`). Then the row goes away (lesson 194), after the stats row of section 7 is written. An unmerged branch keeps its worktree. | Strategy |
| End notice | One mail to the parent: a first line and a typed record (4.5). | Strategy |

### 4.3 When a review runs

A review runs when one of these holds, in every kind that writes:

- the risk classifier finds a reason: security, schema, settings, a deleted test, gate files, or size over
  400 lines or 20 files (`server/src/workers/risk_review.zig:25-28,167-209`);
- the brief marks the step as policy, sandbox or trust (AGENTS.md "Handoff and review");
- the kind is `design` (a design picks defaults for later lanes).

The strategy turns the classifier on for its own run; it does not need the global `review_risky`. The
reviewer is read-only, on the `think` route, at the reported tip. A verdict `changes` must name a blocker
under AGENTS.md "Handoff and review"; a note never blocks. A review after a rework reads only the blockers
and the new commits.

### 4.4 Per kind

| Kind | Default (simple) | Sophisticated variant | Worker role | Checks | Red/green | Review | Rework | Budget (turns) |
|---|---|---|---|---|---|---|---|---|
| `code` | `lane` | `lane_merge` | `exec` | project `checks` | required when the brief names tests; else `not_checked` with reason | 4.3 | 1 | 60 |
| `fix` | `lane` | `lane_merge` | `exec` | project `checks` | required: one `verified` pair for the named test | 4.3 | 1 | 60 |
| `review` | `review` | `review_panel` | `think` | none | none | is the step | 0 | 30 |
| `investigate` | `finding` | `finding_fan` | `think` | none, or the pinned command of the brief | none | none | 0 | 40 |
| `design` | `design` | (same) | `think` | `doc_check` command of the project | none | always, one round | 1 | 60 |
| `docs` | `solo` | `lane` | `exec` | `doc_check` command of the project | none | 4.3 | 0 | 30 |
| `integrate` | `integrate` | `integrate` with delegated publish | `urgent` | fast checks of the project `gate` setting | the lanes' pairs, checked present | exact SHA, by main | fix lane on red | 40 |

"Project `checks`" is the `checks` setting (`server/src/settings/table.zig:441`). For this repo it holds
`zig build check`, `zig build test -Dfilter=<areas>` and `zig fmt --check <changed files>` (AGENTS.md
"Handoff and review"). The strategy names the command; the project names the content. A project without
`checks` gets `blocked` with cause `no_checks` for `lane`, never a silent pass.

### 4.5 The strategies as nets

All baked strategies use the existing handlers (`server/src/nets/handlers.zig:32`), with native Zig guards
and blocks (section 8, lane S3). Guards read typed fields (outcome, status, exit, cause, verdict, dirty,
branch), never text (lesson 140).

#### `solo` (simple: one worker and checks)

| Place | Holds |
|---|---|
| `todo` | brief, kind, role, budget |
| `worked` | worker result |
| `checked` | check result |
| `fallback` | WIP commit and next route |
| `passed`, `blocked` | end tokens |

| Transition | In → out | Handler | Rule |
|---|---|---|---|
| `work` | todo → worked | worker | role route, effort |
| `route_next` | worked → fallback | bash | cause quota, login or content flag: commit WIP |
| `restart` | fallback → todo, blocked | worker or timer | next route; or wait for reset; or `quota_exhausted` |
| `check` | worked → checked, blocked | bash | status pass, clean tree, project check command |
| `report` | checked → passed, blocked | msg | end notice |
| `clean` | passed → (none) | bash, then cleanup receiver | 4.2 cleanup |

#### `lane` (default for code and fix)

`solo` plus proof, review and one rework.

| Place | Holds |
|---|---|
| `todo`, `worked`, `fallback` | as `solo` |
| `check_ready` | clean non-main worktree at tip T |
| `proof_ready` | checks pass at T |
| `review_ready` | proof verified at T, risk reasons |
| `reviewed` | verdict at T |
| `rework_budget` | `{used, max = 1}` |
| `steered` | drift level 1 seen |
| `ready` | pass at T, waits for main's merge |
| `blocked` | cause, stage, facts |

| Transition | In → out | Handler | Rule |
|---|---|---|---|
| `work` | todo → worked | worker | `exec` route |
| `accept` | worked → check_ready, blocked | native | status pass, worktree, branch not main, clean |
| `rework` | worked, rework_budget → worked, rework_budget | msg + wait | status issues and budget left: resume **the same run** with the failed facts (not a new task, unlike `docs/orchestration/lane.md`) |
| `route_next`, `restart` | as `solo` | | |
| `steer` | (drift level 1 event) → steered | msg | one steer mail to the worker |
| `check` | check_ready → proof_ready, worked | bash | project checks; a failure goes back as issues (uses the rework budget) |
| `prove` | proof_ready → review_ready, worked, blocked | native | red/green verdicts of the report (`server/src/workers/red_green.zig:12-20`): `fix` needs `verified`; `code` needs `verified` for each named test, else a `not_checked` reason |
| `classify` | review_ready → ready, review_ready | native | risk reasons empty and kind is not design: go to `ready` |
| `review` | review_ready → reviewed | worker | read-only reviewer, `think` route, tip T |
| `judge` | reviewed → ready, worked, blocked | native | approve: ready; changes with blockers and budget left: rework; else blocked |
| `report` | ready or blocked → (end) | msg | end notice; `ready` names T |

The `ready` token is not a merge. Main merges, or `lane_merge` asks main to approve the SHA.

#### `lane_merge` (sophisticated: lane, review, merge, gate)

`lane` and then the integration part of `integrate` for one tip, as in
[workers-and-nets.md](workers-and-nets.md) section "One lane from start to cleanup": fast checks in the
warm integration clone, main approves the **exact SHA** (ruling 21, `main-plan-1203.md:137`), fast-forward
only if main still equals the recorded old SHA, gate in the background on the published SHA, `green/<sha>`
on a full pass, a fix lane (kind `fix`, route `urgent`) on red. Use it when the project has a `gate`
setting and main delegated the step. Without delegation it stops at `ready`.

#### `review` and `review_panel`

| Variant | Places and transitions | Group policy |
|---|---|---|
| `review` | `todo → reviewed → reported`: one read-only worker on `think`, typed verdict `approve` or `changes` with blockers, then the end notice. No worktree writes. | none |
| `review_panel` | Fan-out of one reviewer per scope (policy, tests, behavior; at most 3), join at the same tip, merge the blockers once each (example `docs/orchestration/examples/review-fan-out-fan-in.md`). | `one_for_all`: a failed member cancels the others; the panel reports `blocked` |

#### `finding` and `finding_fan` (investigate)

| Variant | Behavior |
|---|---|
| `finding` | One read-only worker on `think`, no worktree. The end notice holds the bounded finding. If the brief pins a verifier command (MG pilot 2 in [harness-gains.md](harness-gains.md)), the strategy runs it with the bash handler and attaches exit and tail. |
| `finding_fan` | Up to 4 read-only workers on `exec`, one per sub-question of the brief, group policy `rest_for_one`, then one `think` worker writes the synthesis from their answers. |

#### `design`

`lane` with role `think`, the project's doc check as the check, no red/green, and one review round on
`think` always. The result is `ready` for main's reading and merge. Open user decisions in the doc go
to main as one list in the end notice; the strategy never answers them.

#### `integrate`

The integration net of [workers-and-nets.md](workers-and-nets.md) (lane 7 there), not
`docs/orchestration/integrate.md` as it is: merge the frozen tips in the warm clone, fast checks (`zig build check
-Dgui`, `zig fmt --check`, the `-Dfilter` tests of the merged areas), main approves the exact candidate,
fast-forward, gate after the merge, tag on green, one fix lane per red gate. Disk floor 14 GiB before the
gate (`docs/orchestration/integrate.md`, `check_disk`). Route `urgent`; on quota it waits for the reset, it does not
move to Neon.

### 4.6 The end notice

One first line, then a typed record for nets and tools. The first line is the model-visible text; a test
pins it.

```
lane yw_1234 ready · kind fix · strategy lane (project) · tip 1a2b3c4 · checks 3/3 · red/green verified 1/1 · review none (not risky) · 54 turns · stall 0 s
```

Record fields: `instance`, `kind`, `strategy`, `source` (session, project, skill, baked), `outcome` (ready,
passed, blocked), `cause` (enum), `tip`, `checks {passed, total}`, `red_green {verified, total}`,
`review {verdict, blockers}`, `turns`, `tokens`, `wall_ms`, `stall_ms`, `routes` (the routes used, in order).

## 5. What main decides and what the strategy owns

| Main (judgment) | Strategy (deterministic) |
|---|---|
| The brief: goal, scope, owned paths, criteria, named tests, the kind. | The model and effort of each step, from the routes. |
| Which tasks run, in what order, and how many at once. | Starting, waiting and joining workers. No polling turns. |
| Approval of the exact merge SHA (ruling 21). | Running the checks, reading red/green, deciding if a review runs. |
| Semantic merge conflicts and rulings on model-visible text. | One rework with the failed facts. |
| A changed goal: a new lane, not a rework. | Quota and login fallback with a WIP commit and a new run. |
| The second drift crossing, a stall, a spent budget, a spent route list. | The first drift steer, the stall facts, the budget steer. |
| User questions (ask_user), policy asks, provider consent. | The end notice and the stats row. |
| Cancel and stop. | Cleanup after merge, and the archive of the run folder. |

A strategy never closes a plan step, never approves a merge and never answers a user decision. It may close
a step only through the delegation of workers-and-nets.md decision D1, when main grants it.

## 6. Overrides

### 6.1 The two lookups

A start resolves two things, in this order.

**Kind → strategy reference.** When `start{}` has no `strategy=` and no `net=`:

1. session setting `strategies[kind]`;
2. project setting `strategies[kind]`;
3. a strategies skill (`strategy_skill`, session, then project): see 6.3;
4. the baked default of the kind (table 4.4).

**Strategy name → definition.** For `net_strategy=name` or a name from step 1-4: a strategy of
that name in the session, then a `project.db` row, then a plugin, then the baked native set.

`strategy="plain"` is a baked name: one worker, no net, no checks: today's behavior, for a caller that
orchestrates in codemode. `net=md` (lane NS) starts that net and skips both lookups.

### 6.2 Settings keys

Three new `Key` values in `server/src/settings/table.zig:210-254`, layers project and session (not
global, not project_shared: the repo file only narrows security, `server/src/settings/table.zig:15`).

| Key | Kind | Value | Edge checks |
|---|---|---|---|
| `strategies` | object | `{ "<kind>": "<ref>" }`, for example `{"fix": "lane_merge", "docs": "md:.ymir/strategies/docs.md"}` | Each key goes through `std.meta.stringToEnum(TaskKind, ...)`; unknown is refused with the seven names. Each value parses once into `StrategyRef = union(enum) { baked: BakedStrategy, named: []const u8, md: []const u8 }`. A `named` ref must exist when the start resolves it, not when the setting is written (a plugin can load later). |
| `strategy_skill` | string | a skill name | Must name a skill in the catalog at write time. |
| `worker_routes` | object | `{ "exec": ["provider/model@effort", ...], "think": [...], "urgent": [...] }` | Keys through `stringToEnum(Role, ...)`; each entry splits into model and effort enum; Sonnet ids and unknown efforts are refused. |

`BakedStrategy` is an enum: `plain, solo, lane, lane_merge, review, review_panel, finding, finding_fan,
design, integrate`. The text form exists only at the edges: settings parse, start arguments, notices.

### 6.3 The strategies skill

For teams with their own rules. The skill tells the model how to pick a strategy; it is not loaded into
the session.

- Resolution reaches step 3: `start{}` starts nothing. It returns one result: `strategy needed: kind fix
  has no mapping; skill <name> says how to choose`, the skill body (at most 4 KiB), and the allowed names.
- The caller calls `start{}` again with `strategy=`. One extra round, only for projects that opt in.
- The skill is not selected and not loaded: it lives only in that one tool result.
- A project that wants zero extra rounds writes the mapping instead.

### 6.4 What the model sees

One line in the start result, and nothing to decide:

```
strategy lane · kind code · from baked default
```

The `from` part is one of `session mapping`, `project mapping`, `skill choice`, `baked default`,
`strategy=`, `net=`.

### 6.5 Tests the lane needs

Each rule gets its own assertion (S2 in section 8):

1. No `strategy=`, no settings: kind `code` resolves to `lane`, the line says `from baked default`.
2. Project mapping `{"code": "solo"}`: resolves to `solo`, `from project mapping`.
3. Session mapping `{"code": "lane_merge"}` and project `{"code": "solo"}`: session wins.
4. `strategy="solo"` with a session mapping: the explicit name wins, `from strategy=`.
5. `strategy_skill` set and no mapping: no run starts; the result holds the skill body and the names.
6. `strategy_skill` set and a project mapping: the mapping wins; the skill is not read.
7. A mapping key `"bugfix"`: the settings write is refused and the refusal lists the seven kinds.
8. A mapping value naming an unknown net: the start is refused with the name and the lookup order.
9. `worker_routes` with a Sonnet id: the write is refused.
10. `kind="bogus"` at start: refused, with the seven names.
11. `start{step=N}` on a step with `kind="fix"`: kind `fix` without a `kind=` argument.
12. `worktree=false` and no kind: kind `investigate`.

## 7. Measuring strategies

### 7.1 Metrics per instance

| Metric | Definition | Source |
|---|---|---|
| Turns | Model turns of every actor of the instance, plus main's turns spent on it (main's mail to and from its actors). | run `turns`; `mail` by instance |
| Tokens | Input, output, cache read and write of all its actors. | run usage fields |
| Cost | Price of the tokens. Today 0 in every row: subscription routes have no price. Report tokens until a price exists. | run `cost` |
| Wall and active time | First start to end notice; sum of `active_ms`. | run times |
| Stall time | Time with no progress: quota wait, idle drift, waiting for main, host asleep, a hung tool. | events, timers |
| Rework and fallback count | Reworks, route changes, restarts. | instance log |
| False pass | The instance ended `ready` or `passed`, and later: its tip made a gate red in its changed area; a review found a blocker; a pass had no verified pair that its kind required; it was dropped from integration; or it deleted a test without a ruling. | gate results, reviews, integration log |
| Main interventions | Cancels, model changes and steers by main on its actors. | `event` kinds `cancelled`, `model`; `mail` kind `steer` |

### 7.2 Where the numbers live

Workers are ephemeral (lesson 194): their rows go away. So the strategy writes one stats row per instance
**before** the cleanup removes its runs. The table `run_summary` in the project db already has the fields
for attempts, restarts, tokens, cost, base, tip, landed commit and verdicts, and holds 0 rows today. Add
`kind`, `strategy`, `source`, `turns`, `stall_ms`, `false_pass` (nullable until known) and fill it.
`query{from="strategies"}` groups it by kind and strategy.

### 7.3 Promotion

- Setting `strategy_trial` (project): `{ "<kind>": {"candidate": "<ref>", "every": N} }`. Every Nth start
  of that kind without `strategy=` runs the candidate; the end notice says `from trial`.
- Compare after at least 20 instances per arm in one kind.
- A candidate wins when its false-pass rate is not higher **and** its median turns or median wall time is at
  least 15 % lower. Fewer turns never make up for a false pass
  ([workers-and-nets.md](workers-and-nets.md), section "What main and the user see").
- Promotion of a baked default is a user decision, recorded in `docs/lessons/decisions/`, because default
  routes are user decisions
  ([default routes](../lessons/decisions/default-routes-and-user-decisions-are-checked-before-each-br.md)).
  A project can map the winner earlier for itself.

Baseline today, by run name: done runs mean 79 turns; reviews 19 turns and 7 min; merges and gates 103 min;
150 cancels, 109 of them by main; 72 manual model changes; drift on 175 runs.

## 8. Lane plan

Each lane starts from merged main, takes 25-60 turns, and is accepted when its named test went red, then
green. Code is native Zig; no embedded Lua (lesson 174). Every lane runs `zig build check`, its `-Dfilter`
tests and `zig fmt` on its files. Model-visible texts are pinned by tests in the same commit.

| Lane (turns) | Needs; writing area | Red then green |
|---|---|---|
| S1. Task kind (30-40) | NS merged; `TaskKind` in `server/src/workers/run.zig`, `StartArgs` in `server/src/workers/tools.zig`, planner step `kind`, help text of `start`. | Tests 10, 11, 12 of 6.5; a step without kind keeps today's plan output byte for byte. |
| S2. Resolution and settings (40-55) | S1; `server/src/settings/table.zig` keys `strategies`, `strategy_skill`, `worker_routes`; resolver beside the NS name lookup; start result line. | Tests 1-9 of 6.5. |
| S3. Native strategy nets (45-60) | S1; `server/src/nets/`: a native net form (places, transitions, typed token structs, Zig guard and block functions) on the same engine log, store and recovery as Markdown nets. First nets: `plain`, `solo`. | `solo` with a mock worker and check: pass, check fail, dirty tree, main branch. Crash at every commit recovers to the same marking (as `builtin_nets_test.zig:646`). A Lua net and a native net of the same name: the order of NS decides. |
| S4. Routes and fallback (40-55) | S3; `WorkerArgs.effort` and `role` in `server/src/nets/handlers.zig:132-140`; route resolution; WIP commit and new run on quota, login, content flag. | Mock end cause `quota`: a WIP commit, a new run on route 2 with the branch as base, not a resume. Route list spent: timer to the reset, then `quota_exhausted` after 3 waits. Cause `connection`: no route change (inner retry only). A cross-provider resume of one run never happens. |
| S5. `lane` (50-60) | S4; `lane` net; risk classifier and red/green reads; drift level 1 steer; turn budget steer. | A `fix` report without a verified pair ends `blocked`, not `ready`. A diff that deletes a test starts a reviewer. A non-risky diff skips the review. `issues` twice: one rework, then `blocked`. Drift level 1: one steer mail to the worker; level 2: today's parent notice, once. |
| S6. `review`, `finding`, `design`, `docs` (40-55) | S5; four nets and their `_panel` / `_fan` variants with group policy. | `review` gives a typed verdict and writes nothing. `review_panel` with one failed member cancels the rest (`one_for_all`) and reports `blocked`. `design` always runs one review. `finding_fan` runs the synthesis only after all answers. |
| S7. Cleanup and stats (35-50) | S5; stats row in `run_summary` before ephemeral removal; cleanup after merge; `query{from="strategies"}`; `strategy_trial`. | A merged lane: stats row exists, then the run row and worktree go away, the run folder copy exists. An unmerged branch keeps its worktree. A trial with `every: 2`: starts 2 and 4 run the candidate and say `from trial`. |
| S8. `integrate` and `lane_merge` (50-60) | S5, S7, and workers-and-nets.md lanes 4 and 7; trust review (it updates a ref). | Two tips merge, fast checks pass, approval of the exact SHA, fast-forward. Main moved before the update: refused. Red gate: no tag, one fix lane of kind `fix` on route `urgent`. Without delegation: stops at `ready`. |

After S5, run real `code` and `fix` lanes on `lane` with a trial against `plain` and compare with 7.3
before S8 starts. The baked default table (4.4) changes only by a user decision.

## 9. User decisions (2026-12-04)

The user answered the three open points below on 2026-12-04:

1. Neon high for integration: the `urgent` route falls back to `antigravity/gemini-4-neon` at effort high
   (a new run with the work in progress committed, never a resume on another provider).
2. The host makes the decider call: with a strategies skill set, the host runs the `think` model call that
   returns a strategy name. The caller pays no round; the call is logged and counted in the strategy stats.
3. D1 is granted: `lane_merge` publishes to main after main approves the exact merge SHA, with a
   fast-forward only if main still equals the recorded SHA. The gate runs after the merge.

The questions as they were asked:

1. The `urgent` route has no second model (no Neon for merges, lessons 160 and 188). Choice: wait for the
   reset (proposed), or allow Neon high for integration.
2. The skill tier of 6.3 costs one round per start. Choice: that round (proposed), or a host-side decider
   model call on `think` that returns a strategy name (no round for the caller, a hidden model cost).
3. `lane_merge` publishes only with the delegation of workers-and-nets.md D1. Until the user grants it, the
   sophisticated variant of `code` and `fix` stops at `ready`.
