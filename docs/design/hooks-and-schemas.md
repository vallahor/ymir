# Validate the transition, not the prompt

**Proposal at `ecc2bd55`.** A worker says “the filter test passed.” Before accepting that as a
pass, the host should be able to show **which execution ran that test, for which criterion,
on which tree**. If it cannot, return a refusal to the worker while there is still time to fix
the report. A valid report is not an approval, an approval is not a close, and a close is not
permission to publish a commit.

Ymir already gates calls with policy, confines processes with the sandbox and asks the user for permission. Model-run workers have limit and risk-review hooks; net-run workers have firing guards (workers and nets were separate until 2026-12-06; both now share the workers API). Keep each decision with its present owner. Add one native Zig hook contract at these receivers, not another gate beside them. Give it three
inputs: a typed event, a versioned shape, and a restricted view of host facts. Return either
the admitted value and its evidence, or a field-level refusal. Lua users can add constraints;
they cannot create facts or grant access. No RDF store, inference service, new VM or prompt parser.

Sources: the user's notes on [Frank Coyle's talk](https://www.youtube.com/watch?v=438fSpJ-FjE)
(9:09–11:21, 15:56–16:05, 21:12–25:52) and the repository below. There was no web fetch tool;
the link reader accepts session links, not the [article URL](https://dev.to/dailycontext/your-agent-needs-a-schema-not-a-better-prompt-53bm).
The mapping is a design based on the notes, not a quotation from the article.

## Mapping

| Talk idea | Ymir mechanism | Exists / new | Evidence or starting point |
|---|---|---|---|
| Data flow: check the boundary | Check the assembled answer, each actual call and its result, not tokens as they stream. | Agent loop, gate and batch hooks exist; semantic admissions are new. Stream regex rules are reminders, not proof. | `server/src/agent/agent.zig:1560-1625,3931-3969`; `server/src/agent/tools.zig:69-114,210-229`; `server/src/agent/rules.zig:1-15` |
| Ontology; RDFS/OWL relations | Typed IDs for Run, Attempt, Brief, Criterion, Execution, Tree. One owner per run (functional); look up executions for a criterion (inverse); verify base is an ancestor of tip with Git (transitive). No general inference. | Plan relations exist; exact proof links proposed. | `server/src/workers/planner.zig:31-36,45-94`; `docs/design/workers-and-nets.md:23-55` |
| Pydantic + SHACL | Decode once; require known fields, types, enum tags, counts and bounds. Emit help and schemas from the same declaration. | Tool schemas and per-route checks exist; common input **and output** shape is new. | `server/src/plugin/descriptor.zig:65-76,153-170,517-521`; `server/src/harness/agent_tools.zig:11-20`; `server/src/nets/engine.zig:1106-1124` |
| SPARQL (is the claim true?) | Closed, parameterized lookups into the registered store and authorized checkout. Match the evidence to the brief; a clean exit alone cannot prove a named test ran. | Git/check/test sources exist; host lookup by durable execution ID is new. | `server/src/runner/coordination.zig:3677-3708`; `server/src/harness/TestReuse.zig:1-21`; `docs/design/workers-and-nets.md:57-61` |
| SWRL (business rule) | Bind an event to a typed applicability condition and required predicate; enforce at the state change. | Net guards already route on typed `res`, not text; project-wide admission rules are new. | `docs/workers.md:459-477,438-472`; `server/src/nets/engine.zig:1052-1125,1275-1316` |
| ODRL (governance) | Keep the existing policy decision, role, sandbox and consent. A workflow rule can narrow an allowed action, never widen it. | Existing authority; new refusal reason, not a new permission kind. | `server/src/policy/check.zig:891-930`; `server/src/nets/handlers.zig:1112-1125`; `server/src/plugin/lua_plugin.zig:514-567` |
| PROV-O (where did this fact come from?) | Link a decision to immutable source records, down to the execution, tree and rule version. | Call IDs, typed mail and durable net operation IDs exist; cross-record evidence links are new. | `server/src/agent/tools.zig:41-55`; `server/src/workers/db.zig:275-301,323-345`; `docs/workers.md:482-496` |

**Decision constraints.** The decision exports below are in the **main checkout's**
`docs/lessons/decisions/` (not all are tracked in this worktree):

- `typed-mail-schema-v7-columns-show-in-db-schema-output-approv.md:9-17`: keep the typed
  columns. This approval does not cover arbitrary schema changes. Link existing mail rows;
  do not reclassify message bodies or add an evidence column for every rule.
- `nets-combine-with-workers-and-supervisors-they-do-not-replac.md:13-17` and
  `one-model-nets-and-model-workers-are-both-actors-in-one-tree.md:13-17`: the net orders
  work; the model judges it. One actor address, owner and inbox, not a new hook scheduler.
  `actors-and-nets-share-one-api-strategies-load-per-project-or.md:13-17` and
  `net-and-actor-steps-call-codemode-tools-and-mcp-not-bash.md:13-17`: use the same admitted
  native/MCP/codemode routes. Do not turn checks into shell fragments in hooks.
- `open-differences-follow-the-reference-keep-the-safer-side-th.md:13-17` and
  `db-refuses-an-unregistered-copy-of-the-project-database-also.md:13-17`: keep Git and DB
  reads confined. `main-merges-on-fast-checks-gate-runs-after.md:18-25`: check the candidate
  before merge; the **full gate stays after merge**, and only it produces `green/<sha>`.

## Where events fire

**Inventory first.** The six key opportunities on the user’s slide come first. **Exists** names
the mechanism that already performs the action (not necessarily a plugin API); **new** names
only the missing check. **Not needed** means keep the cited route without another hook.

| Slide event | Ymir point and decision | Status and source |
|---|---|---|
| **UserPromptSubmit** | `before_prompt_submit`: screen the submitted input/attachments against the selected task's input shape, before eager mention reads. Reject to the submitter, not to the provider. Do not judge prompt intent by keywords. | Exists: prompt receiver rejects unsupported images. New: task-specific input shape. `server/src/agent/agent.zig:816-829,849-875` |
| **PreToolUse** | `before_tool_call`: gate the actual call, including nested calls, before effects. | Exists: policy gate and sandboxed spawn. New: domain shape. `server/src/agent/agent.zig:3931-3969`; `server/src/policy/check.zig:891-917`; `server/src/sandbox/guard.zig:1-9` |
| **PermissionRequest** | `permission_request`: host-only. On `ask`, bind the card and reply to the admitted call and nonce; only the authorized user/grant path can approve it. A hook cannot answer the card. | Exists; typed projection new, `server/src/agent/agent.zig:973-994,3957-3968`; `server/src/runner/ask_card.zig:24-39` |
| **PostToolUse** | `after_tool_result`: validate output before it becomes evidence. | Exists: result details and typed net result. New: validate the declared output. `server/src/agent/tools.zig:69-81`; `docs/workers.md:533-556` |
| **Stop** | `before_answer_accept`: guard a proposed successful exit, not user Stop/cancel. | Exists: turn stop and provider block checks. New: evidence for structured claims. `server/src/agent/agent.zig:1575-1581,1604-1625,2595-2626`; `server/src/plugin/provider_hook.zig:71-105` |
| **SubagentStop** | `before_done`: guard the worker report. A dead/interrupted worker has an end cause, not a verified pass. | Exists: runner checks exits; risk review holds risky end notices and detects moved HEAD. New: host proves each criterion. `server/src/runner/coordination.zig:3681-3708`; `server/src/workers/risk_review.zig:1-10`; `server/src/workers/requests.zig:305-329` |
| SessionStart / SessionEnd | Create/close session. Neither action certifies work; no plugin can veto shutdown. | Not needed; `server/src/host/host.zig:2029,2193` |
| Setup | Install, trust and publish descriptors at reload; no implicit setup program. | Not needed; `server/src/plugin/host.zig:289-388,748-821` |
| UserPromptExpansion | Mention expansion uses gated reads; expanded source is data, not a second submission. | Exists; `server/src/agent/mention.zig:1-8` |
| StopFailure | Keep provider failure as a cause; never convert it to an admitted answer. | Exists; `server/src/agent/agent.zig:2580-2593` |
| PermissionDenied | Preserve deny verdict, reason and audit source; no callback to reconsider it. | Exists; `server/src/policy/check.zig:900-917` |
| PostToolUseFailure | Same `after_tool_result`, failed/interrupted variant, not a second dispatch. | Exists: typed failure; use the same output validator; no failure hook; `server/src/codemode/catalog.zig:101-115` |
| PostToolBatch | Codemode **script end**: `after_tool_result` on the outer call includes the ordered nested outcomes. Not `after_writes` and not permission to replay earlier calls. | Exists as script result; new validated projection, `server/src/codemode/catalog.zig:103-116,125-137` |
| SubagentStart / TaskCreated | `before_step_assign` admits the brief at plan creation/assignment and again on start, before spawn. | Exists: plan/start, slot limits and start veto. New: pinned proof contract. `server/src/runner/coordination.zig:1786-1950`; `server/src/host/workers.zig:630-663`; `server/src/workers/limits.zig:19-36`; `server/src/workers/limit.zig:1-9` |
| TaskCompleted | `before_review`, `before_close`; a net routes the admitted `done` result and checks `before_net_fire` on the next transition. One report, distinct review, close and firing. | Exists: verdict, owner close and net guards. New: sealed evidence tied to each transition. `server/src/runner/coordination.zig:2124-2152,2232-2237`; `docs/workers.md:468-492` |
| TeammateIdle | Native idle callback; idle is not completion. | Exists; `server/src/agent/tools.zig:214-218` |
| PreCompact / PostCompact | `before_fold` / `after_fold` context notes. | Exists: fold and plugin hooks; `server/src/agent/fold.zig:1-4`; `server/src/plugin/host.zig:1333-1365` |
| InstructionsLoaded | Trust and assemble project instructions; no validation rule from instruction text. | Not needed; `server/src/agent/prompt.zig:172-203` |
| PreModelSwitch / PostModelSwitch | Model handoff is routing, not a new identity, grant or proof. | Not needed; `server/src/agent/agent.zig:1061,1581-1586` |
| ConfigChange | Reload/publish a new generation, not new authority for live attempts. | Exists; `server/src/runner/reload_slot.zig:1-4`; `server/src/plugin/registry.zig:89-95` |
| CwdChanged / DirectoryAdded | Resolve at the actual call under the existing policy root; a notification cannot add a root. | Not needed; `server/src/policy/check.zig:784,891-917` |
| FileChanged | `file_undo` snapshots write batches for undo; test reuse tracks tree stamps. Neither certifies all external changes. Compare the checked tree/blob at use. | No new watcher needed; `server/src/agent/file_undo.zig:1-13`; `server/src/harness/TestReuse.zig:12-20`; `docs/design/workers-and-nets.md:57-61` |
| WorktreeCreate / WorktreeRemove | Worker preparation and owned cleanup. Record the checkout identity; neither event proves a tip. | Exists; `server/src/workers/prep.zig:440`; `server/src/host/workers.zig:920-934` |
| Notification / MessageDisplay | Native notices and timeline publication. Validate at the sender/state receiver, not while painting text. | Not needed; `server/src/workers/db.zig:282-291`; `server/src/agent/agent.zig:2662-2668` |
| Elicitation / ElicitationResult | `ask_user` card and keyed answer. A reply is not a permission grant. | Exists; `server/src/runner/coordination.zig:4396-4435` |

**One dispatch contract, different authorities.** Move event selection, payload decoding and
refusal transport into `HookPoint`, `Event` and `Refusal`. At each migrated call site the
receiver invokes its existing owner **once**, via a native adapter; do not run an old gate
and a copy of its rules. Preserve original policy text/layer, ask nonce and sandbox error in
the common result. Add schema and fact predicates only to designated admissions. Preserve
specialized success values (context contribution, limit decision, provider mapping); an
observer cannot veto or transform a result. Existing plugin operation names are edge
spellings, not a second event bus. Migrate by receiver with equivalent-result fixtures.

**What stays.** Context hooks (`before_request`, `before_fold`,
`after_fold`) append text or notes; the host runs them in plugin order
(`server/src/plugin/descriptor.zig:11-17`; `server/src/plugin/host.zig:1333-1387`). Provider
request/response and model-list mappings are protocol operations; the response mapper preserves
order and IDs and may map only to offered tool names (`server/src/plugin/provider_hook.zig:10-15,49-105`).
`before_writes`, `after_writes`, `turn_end`, `idle` are native lifecycle callbacks, not per-call
vetoes. Do not repurpose any of these, or a usage-limit decision, as a verification receipt.

Worker limits still choose the strictest result and audit it; their plugin-error fallback stays
`continue` (`server/src/workers/limit.zig:1-9,20-23`). That is not the failure policy for a
required proof. The sandbox still selects the live profile at spawn (`server/src/sandbox/admission.zig:13-32`);
no schema success starts a process directly. Undo, fold and risk review retain their own state.

Proposed closed `HookPoint`. `Event` is a tagged union over this enum. Only tags with an
admission contract below can take a project rule. Other tags adapt existing owner callbacks;
there is no public catch-all subscription.
The trusted envelope supplies project, session, actor, attempt if applicable, event key and
pinned contract digest. No caller field can select another identity or rule set.

```
enum { before_prompt_submit, before_tool_call, permission_request, after_tool_result,
       before_answer_accept, before_done, before_step_assign, before_review, before_close,
       before_merge, before_mail, before_net_fire,
       before_request, before_fold, after_fold, before_writes, after_writes, turn_end, idle,
       run_start, worker_start, usage, provider_request, provider_response,
       models_request, models_response }
```

| Point and payload | Owner and last safe point; existing seam |
|---|---|
| `before_prompt_submit(input,attachment_headers,brief_ref?)` | Submit receiver before expansion. A refused submission yields a typed reason and starts no turn. |
| `permission_request(call,action,key)` | The policy gate owns this event; no user plugin subscription. A denial or missing required grant runs nothing. |
| `before_tool_call(tool,input,call)` | Actual routed receiver, on complete resolved arguments before effect. Direct dispatch already posts to a gate; nested codemode has a separate start/wait seam (`server/src/codemode/catalog.zig:214-243`). Cover nested, streamed, plugin, MCP and net calls, not just the outer script. |
| `after_tool_result(call,outcome,output)` | Producer adapter, before publishing typed details to history/model/net. Results already have text/error/details (`server/src/agent/tools.zig:69-81`). Invalid output is a producer error; preserve original effect ID/outcome, withhold unvalidated data. Never say “nothing ran” or retry an effect automatically. |
| `before_answer_accept(blocks,claims)` | After provider mapping and assembly, **before** accepted history, final display and release of held effects (`server/src/agent/agent.zig:2554,2595-2642`). For guarded answers disable eager execution until accepted; preview deltas are drafts. No verdict on a partial continuation. |
| `before_step_assign(brief,revision)` | Plan/start receiver before dependency or ownership change or worker launch; validate the Brief contract from `docs/design/workers-and-nets.md:29-36,55`. Re-admit after an edit. |
| `before_done(result)` | Authenticated host report receiver, before publishing pass. Today the runner checks supplied exits and then saves the rich result **after** host acknowledgment (`server/src/runner/coordination.zig:3681-3744`; `server/src/workers/requests.zig:305-329`; `server/src/workers/actor.zig:499-508`). |
| `before_review(review)` / `before_close(result_id,step,revision)` | Review is a judgment by the assigned reviewer on the named SHA. Only the owner closes. The planner's receiver checks all criterion links before updating a step. Today approve does not close and `claimed` is permitted (`server/src/runner/coordination.zig:2124-2152,2167-2208,2232-2237`); neither counts as host proof. |
| `before_merge(expected_main,candidate,verified_lanes)` | **New typed publication route**, not a hook on text that looks like `git merge`. Bind approved lane proofs, integration review and fast checks to their respective SHAs, then compare-and-swap main. Existing net reports readiness, not publication (`docs/design/workers-and-nets.md:19-21`). |
| `before_mail(recipient,kind,body_ref)` | Actor inbox receiver before enqueue/dedup commit, not on each delivery. Validate sender/recipient and variant. User hooks see only authorized application mail; private approval wakes, stop and host notices cannot be observed or vetoed by project code (`server/src/workers/db.zig:275-313`). |
| `before_net_fire(net_digest,seq,transition,binding,args_or_outputs)` | After `T.when` enables and `T.run` computes, before begin consumes tokens (or the pure marking commits). A guard returning false is normal; an invalid firing leaves inputs in place, records failure and stops the loop. `T.done` consumes the stored result; it does not rerun the effect (`docs/workers.md:468-496`). |

A merge rule protects only a publication authority the host controls. For enforced projects,
protect the main ref and credentials from worker shells, external Git/MCP and other write
routes; only the admitted publisher can update it. If this isolation is unavailable, label
merge validation advisory, not repository protection. Reconcile a crash by expected and actual
ref plus operation ID, never by a missing process exit.

## Declare the contract once

Use a native `Shape` tagged union and typed `SchemaId` with version. Built-ins are Zig data;
user descriptors and project files decode to the same representation. Proposed edge format
(JSON; whitespace is immaterial). This example is an input for an **owned-path** contract,
not a change to the path forms every existing read tool accepts:

```json
{"v":1,"kind":"schema","id":"owned_input","shape":{"record":[
  {"name":"path","type":"repo_path","required":true},
  {"name":"mode","type":{"enum":["inspect","edit"]},"required":true}
]}}
```

`type` = bounded text, bool, signed integer (min/max), typed ID, digest, repo path, enum,
record, list `{list:T,min:N,max:M}`, tagged variant, or versioned reference to a named shape.
Text has a byte limit; absent is distinct from false, zero, empty or null. Reject unknown or
duplicate keys/tags, wrong versions, cycles, out-of-range numbers and oversize values; never
coerce or truncate evidence. Compile field paths, variant tags and field IDs on registration.
Names unique in their namespace; extension names resolve to typed indices, not new Zig tags.

Bind `(point, subject, v)` to a shape at catalog publication, or at brief admission for a
step. Generate help, provider input schema, decoder and result projection from this binding.
For example (notation: `!` required; `[]a..b` inclusive count):

| Subject | Shape bound to the event |
|---|---|
| Tool input | Owned input above, or the existing tool's declared fields, with domain types where the route requires them. Keep legacy schema outside this profile until explicitly mapped; unsupported constraints must not silently disappear. |
| Tool result | Variant by outcome: `ok {value!:OutputShape}`, `failed {cause!,effect_ref?}`, `refused {reason!}`, `interrupted/timeout {effect_ref?}`. Only routes that define `exit`/counts emit them. Text remains display text, not parsed evidence. |
| Plan step | `Brief@1`: base SHA, owned paths, needs, `criteria!:Criterion[]1..8`; each has unique `n`, approved command and `proof:command\|named_test`. Plan limit 8 steps (`server/src/workers/planner.zig:16-20`). |
| Worker report | `Result@1`: pinned brief, run/attempt, base/tip, `status!:pass\|issues\|blocked`, `criteria!:Finding[]1..8`, red/green pairs and not-checked reasons. Evidence is `observed(check_run,tree,cmd,exit)` or `not_run`, **not** an optional integer that defaults to success. |

Use the **full** Brief/Result/Review definitions and one-row-per-criterion rules at
`docs/design/workers-and-nets.md:27-65`; the table shows projections, not a fourth contract.
Check shape first (is `exit` an integer?), then bindings (does this command belong to the
brief?), then evidence (did this execution finish successfully?). For `blocked`, require the
missing criterion and reason; for `issues`, retain observed failures. A false pass leaves the
attempt open. Preserve today's no-change exception outside the enrolled profile; in v1 the
brief decides the proof, not the worker deciding at `done` that it needs none.

**One validator, at the receiver.** `admit(event, contract, facts)` is a native library call,
not a round trip to a new daemon. Decode and check local shape without I/O. Authenticate,
authorize access with the existing policy/role checks before exposing payloads to plugins or
reading facts. Resolve paths with the authorized root and use the checked handle, not a fresh
path lookup. Preserve existing ask/deny and hard-lock timing. Evaluate applicable native
predicates and pure extension constraints; all must hold. Recheck mutable preconditions at
commit under the owner's transaction or ref fence. Renderer, net and runner may reuse the
shape for help or early diagnostics; the receiver never trusts their “validated” bit.

## Project rules and host facts

Proposed project file: `.ymir/admission.json`, **data**, separate from the stream reminder
files in `.ymir/rules/`. The owner approves a digest from outside the worker's writable
checkout. Bind that revision and plugin fingerprints to the brief; a worker changing the file
cannot weaken the current attempt. Compose required host rules AND project rules AND opted-in
plugin rules. No priority override, automatic fixups, shell, arbitrary SQL or Lua predicates
inside the project file. Example policy:

```json
{"v":1,"rules":[
  {"id":"tip_check","on":"before_done","when":"pass_with_changes","require":"all_criteria_at_tip"},
  {"id":"test_pair","on":"before_merge","when":"lane_requires_named_test","require":"ordered_red_green"},
  {"id":"format","on":"before_merge","when":"candidate_changes_zig","require":"format_covers_changes"},
  {"id":"test_claim","on":"before_answer_accept","when":"has_test_claim","require":"each_claim_observed"}
]}
```

`on`, `when`, `require` are closed enums. A rule is an implication. `when` selects subjects
from the event and trusted brief/diff, not from the worker choosing its own exemptions. A
false selection is not applicable; missing facts needed to select or prove are **unknown**,
which blocks an enforced event. Reject an unsupported point/predicate pairing at load.
Predicates take typed parameters only (e.g. a criterion selector); adding a primitive fact
source requires native code and review. A project can configure a stricter profile without
implementing a reasoner. The native predicates have the following meanings. A project cannot remove a predicate required by the pinned brief or the host:

- `all_criteria_at_tip`: load the brief and actual base, tip, dirty state, scope and rename
  sides. For each criterion resolve its receipt, approved argv/cwd, inputs and checkout.
  For pass require a complete clean tree and exit 0 at that tip; apply the named-test check
  as well when required. Report lists are claims to compare, never discovery inputs.
- `ordered_red_green`: for each behavior/fix criterion of each pinned lane, require two
  distinct ordered executions of the **same** named test/digest and package. Red: intended
  assertion fails on approved base with test change but without fix. Green: actually ran and
  passed at lane tip. An unrelated failure, stale cache or a zero-match filter is not proof.
  At publication also require the fast integration checks for the exact merged candidate.
- `format_covers_changes`: enumerate surviving changed `.zig` paths in candidate vs expected
  main, including rename destinations. Require trusted `zig fmt --check` receipt(s) with exit
  0 covering all those file blobs on that candidate. An edit note or formatting another tree
  is not a format check. Deleted files have no candidate blob to format.
- `each_claim_observed`: a structured `test_passed(package,name,execution)` must resolve to
  that selected test with an executed, passed outcome on the bound tree. Keep `cached_from`
  as a link, not a fresh execution. No blanket certification of natural-language answers.

**Fact view, not query access.** Implement fixed lookups such as `brief_for(attempt)`,
`criterion(brief,n)`, `execution(check_run)`, `changed(base,tip)` and `review_for(candidate)`.
Use indexed, bounded reads from the owning project/planner store and policy-admitted Git and
check adapters. Bind project, actor, attempt, revision and for integration the authorized lane
set *before* following a link. A caller-supplied SHA, SQLite file, stdout, tool-call argument,
`mail.text` or plugin result cannot manufacture a host fact. If a route lacks a trusted typed
producer, return “no evidence”, not “false” or a parsed log. For checks run against mutable
trees, bind an immutable input snapshot or reject proof if stability cannot be established.

**Provenance.** Proposed immutable receipt header: `id, source_kind, source_id, project, run,
attempt, sequence, base, tip, tree, payload_digest`. The typed source variant gives a tool
call ID and nested op for execution, a check receipt ID plus runner/test selector and log hash
for test results, repository + object IDs for Git, or store + row key + revision for DB facts.
Derived facts carry parent receipt IDs. A decision records event key, schema version, rule-set
digest, rule ID, outcome and the evidence IDs actually compared (including missing keys).
Show `criterion 2 → execution 81 → run A / call 9 → tree T at commit C`; never store credentials,
raw model reasoning or entire logs in the event. Reads of evidence require the same scope as
the source. An unavailable log is not an excuse to substitute another execution.

Seal the result/digest with the accepted state, indexed by attempt + event key. Identical replay
returns the same receipt; conflicting replay fails. Across stores, persist a pending handoff
before exposing terminal success; complete it by ID after restart. Git publication needs its
own expected-ref reconciliation. Audit refusals separately; no successful step, consumed mail,
closed operation or green tag follows from a refusal alone.

## Three failures at the boundary

1. **Worker reports pass without a check.** Criterion 1 requires a command on changed tip C.
   Today omitting checks is refused but giving `{cmd,exit=0}` passes the runner's exit test.
   In v1 a well-formed `pass` row with `not_run` reaches `tip_check`; no matching execution
   exists. Reply: `before_done tip_check: criteria[1].evidence: expected an exit 0 receipt on C;
   got not_run. Run the brief's check, or report blocked with the reason.` No pass or child-end
   success is visible. Running the approved check yields an ID; resubmitting on C can seal it.
2. **A tool gets the wrong path.** In an owned-path step, the model asks to edit
   `../other/src/a.zig`. It is a string but not an admissible `repo_path`. Reply:
   `before_tool_call owned_input@1: input.path: expected a path within the assigned worktree;
   got a parent escape. Use a path from brief.owns.` A list instead of a string fails shape at
   the same field. A symlink escape fails authorized resolution, and an in-root unowned file
   fails scope. No read/write or contents leak. Retry with the owned `src/a.zig`; ordinary
   write policy still decides whether that edit may run.
3. **The model claims a test passed that never ran.** Exit 0 for a filter with zero matches is
   not a pass of `parser/empty`. On a verification step require a typed claim block (or an
   explicit `not_checked` reason), adjacent prose optional. A candidate claims execution 81.
   The host finds the matching call but no executed test row. Reply: `before_answer_accept
   test_claim: claims[1].execution: expected parser/empty ran and passed; receipt 81 matched
   0 tests. Run the named test or mark it not checked.` Do not publish a verified answer or
   end the step. Send the refusal back once per attempt at repair, bounded by the turn limit;
   on exhaustion stop as blocked. In ordinary chat “it passed” remains commentary, not proof.

All examples use the same refusal record: `{event_key,point,subject,schema,field_path,code,
rule?,expected,actual_safe,repair,evidence_ids}`. Preserve one-based criterion numbers. Render
model text from this record; redact foreign IDs/paths and secrets. An invalid tool output says
whether an effect ran. Existing unguarded routes keep their refusal strings and tests.

## User extensions and GUI

A user Lua plugin's existing `register` returns descriptors (`docs/plugins.md:7-31`). Add
three descriptor kinds: `schema` as above; `rule` with the same rule fields plus version;
`hook`, e.g. `{"kind":"hook","id":"review_scope","v":1,"on":"before_review"}`. The host calls
`hook.review_scope` with an immutable, scoped projection of the admitted shape and fact refs.
Its only replies are `{decision:"continue"}` or `{decision:"refuse",field,reason}`. A schema
can type the plugin's own tool output; on built-ins a constraint may only narrow the host
shape. Rule IDs are namespaced. Nothing can rewrite a candidate, emit a receipt or override
a denial. Existing native plugins remain trusted code, not a proposed sandbox.

Use descriptor/registry publication (`server/src/plugin/registry.zig:54-95`) and bounded
invocation (`server/src/plugin/invoke.zig:64-112`). Require explicit project enrollment of
versioned constraints from an enabled, content-trusted package; provider consent alone grants
no validation role. Registration and admission callbacks are **pure**: no `ymir.call` or
recursive hook dispatch. For effects use a separate ordinary plugin tool via `ymir.call`,
which still goes through the harness gate. No embedded Lua prelude or new runtime
(`AGENTS.md:26-44`). Evaluate outside registry/DB locks against a pinned generation, then
fence the commit. Missing/revoked required plugin blocks, never silently drops its rule.
Proposed caps: 64 KiB descriptor/event projection, 16 shape levels, 64 project rules, 8 hooks
per event, 100,000 evaluator steps total and a cancellation deadline. Bound fact rows/bytes
per lookup; a limit, malformed reply, timeout or stale generation yields a typed refusal.
Run host checks first, then project rules by ID, then plugins by package and descriptor ID;
stop at the first refusal. Do not truncate input into a passing shape.

**No new GUI tab.** Put “Refused · tip_check” on the existing tool/worker timeline row. Expand
it to see criterion, expected vs observed, repair and authorized receipt links. In the plan
show the still-open criterion with the same reason; in the net detail show transition, sequence
and whether tokens stayed put or a result awaits settlement. Use typed wire details, not client
revalidation or a regex over refusal text. Reuse `ui/app/pages/chat/timeline/timeline_view.zig:5202,6319` and the
existing `plan_view.zig` and `net_panel.zig` in `ui/app/`. Keep the error mark distinct from the
muted body (`docs/lessons/decisions/a-failed-tool-s-output-body-is-danger-text-not-danger.md:18-24`).

## Implementation order (proposed ownership, not work in this lane)

| Lane / depends on | Owned files or regions | Acceptance at the public route |
|---|---|---|
| 1. Contracts | New `server/src/admission/{event,shape,refusal}.zig`; schema bindings in `server/src/harness/catalog.zig` | Map the existing hook families to one event enum/refusal path. One fixture generates input help and validates input/output. Unknown tag/version, duplicate field, count overflow and wrong type name the same field in model and structured refusals. |
| 2. Evidence and predicates / 1 | New `server/src/admission/{facts,rules,receipts}.zig`; `server/src/runner/CheckCatalog.zig`, `red_green_run.zig`, registered store migration | Persist a real named execution, recover by ID after restart. Reject foreign, stale, skipped and zero-match proof. Compare red/green and format coverage on two distinct trees. Refuse a worker-edited policy revision. |
| 3. Prove one guarded lane / 2 | `server/src/runner/coordination.zig`, `server/src/workers/{planner,requests,actor,tools}.zig`, `server/src/host/plans.zig` | At assign/done/review/close, one valid brief seals exactly once. Example 1 stays open; `claimed` cannot close enrolled work; self-review and stale tips fail. Crash after sealing, resume without duplicate result. |
| 4. Tool and answer boundaries / 1, 2 | `server/src/agent/{agent,tools}.zig`, `server/src/harness/agent_tools.zig`, runner model and codemode catalog adapters | Invalid prompt starts no mention read; a hook cannot grant an ask. Run examples 2 and 3 on direct and streamed/nested routes. Denied call has no effect; guarded draft cannot launch a write. Invalid output from a completed write reports it once. Normal chat and existing policy refusals unchanged. |
| 5. Net, mail and publication / 2–4 | `server/src/nets/{engine,handlers}.zig`, `server/src/workers/db.zig` (mail receiver), `server/src/host/net_driver.zig`, new `server/src/git/publish.zig` | Refused binding consumes no tokens; replay settles once. Forged notice cannot supply proof. Move main between check and publish: no update. Missing pair or candidate format receipt blocks; approved exact candidate starts one post-merge gate. Independently review confinement. |
| 6. User descriptors / 1–4 | `server/src/plugin/{descriptor,registry,host,invoke,lua_plugin}.zig`, `docs/plugins.md` | A trusted package adds one shape, rule and pure veto. Reject duplicate, I/O, excessive steps and a removed required plugin without weakening admission. An ordinary plugin tool still gets a policy denial. Existing fold/limit/provider callbacks execute once and keep their original reply/failure behavior. Obtain trust review. |
| 7. Show the decision / 3–6 | Refusal detail projection in runner message log/wire, `ui/app/{timeline_view,plan_view,net_panel}.zig` | Replay the same refusal after restart. Existing row shows rule, field, repair and authorized proof; denied source stays hidden. No new tab, no green mark for a refused step. |

## Decisions for the user

1. Start with v1 on explicitly enrolled delegated steps, or require it for all code workers?
   Recommend opt-in first; keep manual/no-change work distinct from a verified pass.
2. Require typed test claims only when the brief asks for proof, or for every final answer?
   Recommend the former. Never infer a verified test from prose.
3. May an enrolled project plugin block a transition, or only report a warning? Recommend a
   veto only when the owner pins it as required. Removing it requires a new approved revision.
4. Should Ymir own a protected main publication route, or only verify proposed candidates?
   Recommend advisory until the protected ref and exact-tip publisher are available. Neither
   choice moves the full gate before merge.
