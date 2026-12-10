# Coordination Surface: `workflow.*`, `agent.*`, and `subagent.*` Only

This design defines the plan to cut Ymir's model-facing coordination surface to three namespaces: `workflow.*`, `agent.*`, and `subagent.*` (plus the host-checked completion verbs `done{}` and `deliver{}`). It covers design only; it changes no code.

Code pointers and line numbers match commit `b06852297` on 2026-12-10.

## 1. Binding Decisions and References

Every rule below binds this design:

- **One route only** (`docs/lessons/decisions/coordination-surface-workflow-agent-subagent-only-start-goes.md`): models coordinate only through `workflow.*` (`workflow.start{}` for main; `workflow.run{}` for orchestrator), `agent.*` (`orchestrator`, `oracle`, `status`, `summarize`), and `subagent.*` (task start verbs plus `list`, `status`, `msg`, `cancel`, `wait`, `handoff`, `cleanup`). Redundant calls are deleted, not aliased.
- **Host enforcement and inline mode** (`docs/lessons/decisions/surface-constraints-the-host-forces-the-workflow-agent-and-s.md`): enforce routes in the host via per-role tool catalogs, typed refusals that name the allowed call, strict input schemas, and host-validated typed `done{}` / `deliver{}` results. Every stage verb supports `inline=true` so main or an orchestrator can run a stage locally and finish it with `deliver{}`.
- **Surface goals** (`docs/lessons/decisions/surface-goals-lose-nothing-manage-better-host-side-determini.md`):
  - **G1 (lose nothing):** the route owns the branch ledger, commitment and request rows, and evidence-checked cleanup.
  - **G2 (manage better):** tasks, models, slots, and disk route through one control surface.
  - **G3 (host-side determinism):** handoffs, prefetch, checks, merge checks, reports, and cleanup run in the host, not from model memory.
  - **G4 (models think less):** descriptions, triggered guides, and typed results name the next call directly.
- **Market names and task verbs** (`docs/lessons/decisions/names-follow-the-market-orchestrator-subagent-orchestration-s.md`): top-level sessions are `agent.*`; child runs are `subagent.*`. Native JSON tools use single role-enum schemas because tool names cannot hold dots; codemode exposes dotted helpers. Subagents start by task verb (`code`, `fix`, `investigate`, `design`, `docs`, `review`, `eval`, `summarize`, `specialist`, `rework`, `integrate`, `repro`, `bench`, `extract`, `ask`). No `refactor` or `explore` verb.
- **Inline workflows** (`docs/lessons/decisions/inline-workflows-via-inline-true-on-workflow-run-start-and-i.md`): closed `ExecMode` (`subagents`, `inline_local`, `inline_background`), `workflow.run{..., inline=true}`, `workflow.start{..., inline=true}`, and `--- inline=true` header.
- **Deterministic handoff** (`docs/lessons/decisions/handoff-is-deterministic-the-host-builds-the-packet-from-sto.md`): handoff packets build in the host from stored DB and git state with no LLM turn.
- **No nets** (`docs/lessons/decisions/nets-become-workflow-plus-agents-the-word-net-leaves-the-pro.md`): workflows replace nets everywhere.
- **Model-visible text changes** (`docs/lessons/decisions/model-visible-text-may-change-to-do-better-it-no-longer-has-t.md`, `docs/architecture/model-text.md`, `docs/lessons/decisions/workflow-bench-measures-first-delivery-correctness-and-saved.md`):
  - Tool results follow `fx2` (TOON 4.4 with `summary:`, `shown:`, path grouping, `samehdr`, `rawtail`, dropped empty columns, clean UTF-8).
  - Change one model-visible text piece per bench arm (bench v4, A/B, 5 runs).
  - Keep a text change only if bench results are not worse on first-delivery correctness, main-model rounds, calls, cost, and time. Never cut text that teaches the model.
  - Update golden files in the same commit as the text or renderer change.
- **Runtime architecture** (`docs/how-ymir-works.md`, section 7): one scheduler in the host (`server/src/subagent/scheduler.zig`), pure actor state transitions (`server/src/subagent/actor.zig`), SQLite `project.db` mail/request channel (`server/src/subagent/db.zig`), git facts at `done{}` (`server/src/subagent/git_facts.zig`), evidence-checked worktree cleanup (`server/src/subagent/cleanup.zig`), claims bus (`server/src/subagent/bus.zig`), planner store (`server/src/subagent/planner.zig`), and oracle routing (`server/src/subagent/oracle.zig`).

---

## 2. Database Usage Evidence (Last 14 Days)

Window: **2026-11-26T21:55:08Z to 2026-12-10T21:55:08Z** (`created >= 1795730108815`, 14 days before `1796939708815`).

### 2.1 Queries Run

1. **Project DB runs and lifecycle events** (`db{name="project"}`):
   ```sql
   SELECT state, COUNT(*) AS n
   FROM run WHERE created >= 1795730108815
   GROUP BY state ORDER BY n DESC;

   SELECT COALESCE(json_extract(data, '$.role'), 'unknown') AS role,
          COALESCE(json_extract(data, '$.kind'), '') AS kind,
          COUNT(*) AS n
   FROM run WHERE created >= 1795730108815
   GROUP BY role, kind ORDER BY n DESC;

   SELECT kind, COUNT(*) AS n
   FROM event WHERE at >= 1795730108815
   GROUP BY kind ORDER BY n DESC;
   ```
2. **Direct tool calls and `coord` verbs** across main session `s_beb2157fda205735` (seq `62652..382680`, chunked to stay within `db{}` row size limits) and every readable subagent `session.db` from `SELECT id FROM run WHERE created >= 1795730108815`:
   ```sql
   SELECT json_extract(data, '$.data.tool') AS tool,
          CASE WHEN json_extract(data, '$.data.tool') = 'coord'
               THEN json_extract(data, '$.data.args.verb') ELSE '' END AS verb,
          COUNT(*) AS n
   FROM item
   WHERE kind = 'tool_call' AND seq >= ? AND seq <= ?
   GROUP BY tool, verb;
   ```
3. **Codemode script helper invocations** (`json_extract(data, '$.data.args.code') LIKE '%<helper>{%'`) across main session `s_beb2157fda205735` (9,861 scanned scripts; 1 seq chunk `342652..362651` skipped due to `db: TooBig`) and all 493 readable subagent `session.db` files (26,300 scripts; 83 of the 576 runs are workflow or cleaned-up runs without a `session.db`).

*Measurement caveat:* SQL `LIKE` on `args.code` counts scripts whose Lua source contains the token `<name>{` (or `me(` / `parent(` / `siblings(`). This includes mentions inside quoted task briefs or code edits, so it is an upper bound for codemode scripts. Direct `item` tool calls (`coord.*`, `worker`, `msg`, `claim`, `lesson_store`) are exact counts.

### 2.2 Summary Totals (14 Days)

- **`project.db` `run` table:** 576 runs (`490 done`, `57 failed`, `27 cancelled`, `2 running`), all under `s_beb2157fda205735`.
  - Role/kind breakdown shows active migration: legacy `worker/code` (176), `worker/` (50), `worker/fix` (39), `worker/investigate` (25), `worker/review` (5), `worker/design` (2), `supervisor/integrate` (1) vs new `reviewer/review` (128), `workflow/code` (65), `subagent/code` (49), `subagent/design` (13), `orchestrator/code` (11), `subagent/investigate` (5), `orchestrator/integrate` (3), `reviewer/fix` (2), `subagent/docs` (2).
- **`project.db` `event` table:** 1,963 run lifecycle events (`status` 1,162, `start` 324, `done` 258, `cleanup` 185, `failed` 59, `cancelled` 15).
- **Direct coordination tool calls (`item` rows):**
  - Main session `s_beb2157fda205735` (50 seqs `357552..357601` hit `TooBig`): `codemode` 11,188; `coord` 1,472 (`coord.start` 809, `coord.msg` 516, `coord.subagent` 75, `coord.worker` 72); `lesson_store` 244; `worker` 141; `claim` 44; `worker_look` 3.
  - 493 subagent `session.db` files: `codemode` 26,296; `msg` 1,356; `claim` 249; `worker` 207; `coord` 191 (`coord.start` 186, `coord.subagent` 3, `coord.worker` 1); `lesson_store` 60; `search_index` 4.

---

## 3. Coordination Surface Inventory

Every coordination call a model can reach today (or that refuses with a removed-call error) is listed below across six surfaces:
1. **Codemode helper** (`server/src/codemode/codemode.zig`, `server/src/codemode/helpers.zig`, `server/src/subagent/subagent.zig`, `server/src/subagent/route.zig`)
2. **`help.zig` `SIGNATURES`** (`server/src/codemode/help.zig`)
3. **Tool list** (`server/src/subagent/tools.zig`, `server/src/subagent/subagent.zig`, `server/src/runner/session_catalog.zig`)
4. **Handlers** (`server/src/runner/coordination.zig`, `server/src/subagent/tools.zig`)
5. **Role texts & prompts** (`server/src/agent/prompt.zig`, `server/src/agent/roles/*.txt`, `server/src/codemode/description.zig`, `server/src/agent/guide.zig`)
6. **Wire methods** (`server/src/wire/methods.zig`)

Usage columns show **14d scripts (main / subagent)** and **14d direct tool calls** where applicable.

### 3.1 Top-Level and Legacy Coordination Calls

| Call | Codemode helper | `help.zig` `SIGNATURES` | Tool list (`subagent/tools.zig`) | Handler (`coordination.zig` / `tools.zig`) | Prompts & role texts | Wire method (`wire/methods.zig`) | 14d usage (main / sub; direct) | Fate |
|---|---|---|---|---|---|---|---|---|
| `start{}` | Removed pre-run (`subagent/route.zig:72,150`) | Absent | Legacy `coord` enum `"start"` (`tools.zig:402`) | `coord_tool` `.start` -> `.subagent` (`coordination.zig:654`) | Stale `"start{}"` in `tools.zig:399` | `subagents/start` (`methods.zig:92`) | 736 / 370; `coord.start` 809 / 186 | **delete** (keep `RemovedCall` refusal; remove `coord` `.start` alias and `COORD_DESCRIPTION` mention) |
| `start_subagent{}` | Removed pre-run (`subagent/route.zig:73,152`) | Absent | Absent | None | None | — | 0 / 0 | **delete** (keep `RemovedCall` refusal) |
| `plan{}` | `COORDINATION` `.plan` (`helpers.zig:101`; create refused at `route.zig:78,157`) | `help.zig:6-9` | Listed `"plan"` (`tools.zig:217-229`) | `coordination.zig:1951`; `tools.zig:704-707` | `description.zig:181,195`; `guide.zig:175` | `plan/read` (`methods.zig:98`) | 67 / 93 | **delete** (replace read with `query{from="plans"\|"steps"}`, multi-step with `workflow.*`; add full `RemovedCall` refusal) |
| `plan_create{}` | Removed pre-run (`subagent/route.zig:79,158`) | Absent | `"plan"` action `create` (`tools.zig:168`, refused by route) | `tools.zig:704` | None | — | 1 / 0 | **delete** (keep `RemovedCall` refusal; remove `"plan"` tool) |
| `close{}` / `step_done{}` | Removed pre-run (`subagent/route.zig:80-81,159-160`) | Absent | Absent | None | None | — | `close` 42 / 43; `step_done` 1 / 0 | **delete** (keep `RemovedCall` refusals; host closes steps at `done{}`) |
| `worker{}` / `workers{}` / `worker_look{}` | Absent (renamed to `subagent`; not in `RemovedCall`!) | Absent | Absent (older logs had `worker`/`worker_look`) | None | None | — | `worker` 194 / 221 (direct 141 / 207); `workers` 6 / 0; `coord.worker` 72 / 1; `worker_look` direct 3 / 0 | **delete** (add `worker`, `workers`, `worker_look`, `subagent.worker` to `RemovedCall` so stale calls get typed refusal naming `subagent.<verb>{}`) |
| `review{}` | Removed pre-run (`subagent/route.zig:82,161`) | Absent | Absent | None | `roles/orchestrator.txt:7` still says `reviewer (kind="review")` | — | 56 / 151 | **delete** (keep `RemovedCall` refusal; fix `orchestrator.txt:7` to `subagent.review{of=...}`) |
| `msg{}` | `COORDINATION` `.msg` (`helpers.zig:102`; also bound as `subagent.msg` at `codemode.zig:5128`) | `help.zig:51-53` | Listed `"msg"` (`tools.zig:231-237`) | `coordination.zig:977`, `917`; `tools.zig:708,3491` | `description.zig:189,197`; `roles/oracle.txt:2`; `roles/subagent.txt:3`; `help.zig:79` | `mail/send`, `mail/call`, `mail/reply` (`methods.zig:102-104`, served `.none`) | 942 / 262; direct `msg` 0 / 1,356; `coord.msg` 516 / 0 | **merge into `subagent.msg{}`** (unlist standalone `"msg"` tool; see Open Question 1 on bare `msg{}`) |
| `deliver{}` | `COORDINATION` `.deliver` (`helpers.zig:113`) | `help.zig:46-50` | Absent (helper only) | `coordination.zig:6501` | `description.zig:185,188`; `guide.zig:194` | — | 23 / 116 | **keep** (host-checked completion call for `inline=true` stages; binding in `surface-constraints`) |
| `done{}` | `COORDINATION` `.done` (`helpers.zig:112`) | `help.zig:43-45` | Absent (helper only) | `coordination.zig:6365` | `description.zig:187,196,202`; `roles/orchestrator.txt:1`; `roles/subagent.txt:4` | — | 644 / 1,244 | **keep** (host-checked terminal result call; binding in `surface-constraints`) |
| `report{}` | Removed pre-run (`subagent/route.zig:83,163`) | Absent | Absent | None | None | — | 6 / 56 | **delete** (keep `RemovedCall` refusal naming `done{}`) |
| `handoff{}` (bare) | Removed pre-run (`subagent/route.zig:91,173`) | Absent (pinned absent at `coordination.zig:25482`) | Unlisted `"handoff"` (`tools.zig:279-287`) | `tools.zig:727-737` | None | — | 13 / 29 | **delete** (keep `RemovedCall` refusal naming `subagent.handoff{id=...}`; remove leftover `"handoff"` tool entry in `tools.zig:279`) |
| `changes{}` | `COORDINATION` `.changes` (`helpers.zig:104`) | `help.zig:57-61` | Unlisted `"changes"` (`tools.zig:270-277`) | `coordination.zig:4189`; `tools.zig:715-726` | None in `description.zig` | — | 6 / 57 | **merge into `subagent.changes{}`** (or `agent.changes{}`; unlist/delete bare `changes{}` after migration) |
| `lesson{}` / `lessons{}` | `NATIVES` `.lesson` / `.lessons` (`helpers.zig:61-62`) | `help.zig:175-189` | Listed `"lesson_store"` (`tools.zig:363-367`) | `coordination.zig:524,585-609` | `description.zig:107-108` | — | `lesson` 229 / 18; `lessons` 110 / 141; `lesson_store` direct 244 / 60 | **keep `lesson{}`** (knowledge write; optional `subagent.lesson{}` alias — Open Question 3; sibling lane shrinks `lessons{}` read to `query{from="lessons"}`) |
| `wait{}` | `COORDINATION` `.wait` (`helpers.zig:100`; wrapped by `lua_wait_any` at `codemode.zig:2647-2663`) | `help.zig:54-56` | Unlisted `"wait"` (listed for subagents at `tools.zig:4699`) | `coordination.zig:2090,260`; `tools.zig:709` | `description.zig:189,197`; `guide.zig:202` | — | 53 / 1,120 | **merge into `subagent.wait{}`** (support `subagent.wait{mail=true}` and turn-end wait; see Open Question 1) |
| `wait_mail{}` / `wait_subagents{}` | Removed pre-run (`subagent/route.zig:88-89,170-171`) | Absent | Absent | None | None | — | `wait_mail` 1 / 0; `wait_subagents` 0 / 0 | **delete** (keep `RemovedCall` refusals; update `wait_mail` refusal if bare `wait{}` merges) |
| `consult{}` | Removed pre-run (`subagent/route.zig:76,156`); internal backing for `agent.oracle` (`codemode.zig:5148`) | Absent | Unlisted `"consult"` (`tools.zig:247-257`) | `coordination.zig:1232`; `tools.zig:739-746` | None | — | 12 / 37 | **delete** (replace internal backing with native `agent` tool `.oracle`; keep `RemovedCall` refusal) |
| `ask_user{}` | `Helper.ask_user` (`helpers.zig:89`, not in `COORDINATION`; routed via catalog global) | Absent | Listed `"ask_user"` (`tools.zig:346-354`) | `coordination.zig:8218`; `tools.zig:756` | `description.zig:191,198`; `roles/oracle.txt:2` | `request/dialog`, `request/respond` (`methods.zig:114-115`) | 0 / 8 | **merge into `subagent.ask{options}`** (or keep user-card primitive behind `subagent.ask{}`) |
| `approval{}` | Exposed as listed catalog tool (`codemode.zig:2592`) | Absent | Listed `"approval"` (`tools.zig:337-344`) | `tools.zig:747` | None | `request/approval` (`methods.zig:113`) | 1 / 2 | **merge into `subagent.ask{}` / `agent.*`** (unlist standalone tool; only main/orchestrator answers approvals) |
| `decide{}` | `COORDINATION` `.decide` (`helpers.zig:114`) | Absent | Absent (also workflow sandbox global `runtime.zig:1378`) | `coordination.zig:7984` | None | — | 12 / 33 | **merge into `workflow.*`** (keep `decide()` inside workflow sandbox `runtime.zig:1378`; remove bare codemode global) |
| `decision{}` / `decisions{}` | `COORDINATION` `.decision` (`helpers.zig:111`); listed catalog `"decisions"` | `help.zig:70-74` (`decision`) | Listed `"decisions"` (`tools.zig:299-307`) | `coordination.zig:2014` (`decision`), `tools.zig:752` (`decisions`) | `description.zig:191,198` (`decisions`) | — | `decision` 4 / 9; `decisions` 0 / 6 | **delete** (`decisions` covered by `query{from="decisions"}`; fold `decision{}` into `workflow.*` or `lesson{}`) |
| `claim{}` | `COORDINATION` `.claim` (`helpers.zig:110`) | `help.zig:62-63` | Listed `"claim"` (`tools.zig:289-297`) | `coordination.zig:838,769`; `tools.zig:748` | `prompt.zig:38`; `description.zig:125,127,161` | — | 74 / 818; direct 44 / 249 | **keep** (workspace file-edit lock, paired with `edit{}`; not a delegation route; Open Question 3) |
| `backlog{}` | `COORDINATION` `.backlog` (`helpers.zig:115`) | Absent | Absent | `coordination.zig:9688` | None | `x-ymir/backlog/*` (`methods.zig:140-143`) | 6 / 19 | **delete** (reads via `query{from="backlog"}`; writes move to host / `workflow.*`) |
| `branch{}` | `COORDINATION` `.branch` (`helpers.zig:116`) | Absent | Absent | `coordination.zig:9368` | None | — | 6 / 32 | **delete** (G1/G3: host updates branch ledger on start/done/review/merge; reads via `query{from="branches", db="project"}`) |
| `request{}` | `COORDINATION` `.request` (`helpers.zig:117`) | Absent | Absent | `coordination.zig:9758` | None | — | 11 / 35 | **delete** (G1/G3: host owns request lifecycle; reads via `query{from="requests"}`) |
| `commitment{}` | `COORDINATION` `.commitment` (`helpers.zig:119`) | Absent | Absent | `coordination.zig:10623` | `session_catalog.zig:609` | — | 22 / 27 | **delete** (G1/G3: host owns commitment rows via workflow stages; reads via `query{from="commitments"}`) |
| `me()`, `parent()`, `siblings()` | `COORDINATION` `.me`, `.parent`, `.siblings` (`helpers.zig:105-107`) | `help.zig:75-81,202-216` (leaks `"sup:<session>"`) | Absent | `coordination.zig:4216` (returns `"sup:<session>"`) | `description.zig:162` | — | `me` 56 / 742; `parent` 0 / 67; `siblings` 0 / 29 | **keep or merge into `agent.status{self=true}`** (fix `"sup:<session>"` leak first; Open Question 6) |
| `children()`, `subagent{}`, `subagents{}`, `subagent_activity{}`, `brief_of{}`, `subagent_look{}` | Removed pre-run (`subagent/route.zig:84-92,164-175`) | Absent | Absent | None | None | — | `children` 12 / 0; others 0 / 0 | **delete** (keep `RemovedCall` refusals) |
| `coord` (tool) | Internal nested call record (`codemode.zig:5075`) | Absent | Listed `"coord"` (`tools.zig:382-386,399-403`) | `coordination.zig:624-672` | Stale `start{}` in `tools.zig:399` | — | Direct 1,472 / 191 | **unlist** (internal data tool only; remove `.start` verb enum and `"start{}"` text) |

### 3.2 `subagent.*` Verbs

| Verb | Codemode helper (`codemode.zig` / `subagent.zig`) | `help.zig` `SIGNATURES` | Tool list / Input schema | Handler (`coordination.zig`) | Prompts & role texts | Wire method | 14d usage (main / sub) | Fate |
|---|---|---|---|---|---|---|---|---|
| `subagent.code{}` | `subagent.zig:23`; `codemode.zig:5109` | `help.zig:10-17` | `SUBAGENT_TOOL` (`subagent.zig:108-128`); `input_check.zig:29` | `coordination.zig:1593` | `description.zig:84,171-184`; `guide.zig:179,191` | `subagents/start` (`methods.zig:92`) | 98 / 148 | **keep** |
| `subagent.fix{}` | `subagent.zig:24`; `codemode.zig:5110` | `help.zig:10` | `SUBAGENT_TOOL`; `input_check.zig:30` | `coordination.zig:1593` | `description.zig:172,182` | `subagents/start` | 12 / 37 | **keep** |
| `subagent.investigate{}` | `subagent.zig:25`; `codemode.zig:5111` | `help.zig:10` | `SUBAGENT_TOOL`; `input_check.zig:31` | `coordination.zig:1593` | `description.zig:182` | `subagents/start` | 9 / 11 | **keep** |
| `subagent.design{}` | `subagent.zig:26`; `codemode.zig:5112` | `help.zig:10` | `SUBAGENT_TOOL`; `input_check.zig:32` | `coordination.zig:1593` | `description.zig:182` | `subagents/start` | 16 / 10 | **keep** |
| `subagent.docs{}` | `subagent.zig:27`; `codemode.zig:5113` | `help.zig:10` | `SUBAGENT_TOOL`; `input_check.zig:33` | `coordination.zig:1593` | `description.zig:182` | `subagents/start` | 6 / 12 | **keep** |
| `subagent.review{}` | `subagent.zig:28`; `codemode.zig:5114` | `help.zig:11` | `SUBAGENT_TOOL`; `input_check.zig:34` | `coordination.zig:1593` | `description.zig:182`; `guide.zig:192,208` | `subagents/start` | 63 / 90 | **keep** |
| `subagent.eval{}` | `subagent.zig:29`; `codemode.zig:5115` | `help.zig:11` | `SUBAGENT_TOOL`; `input_check.zig:35` | `coordination.zig:1593` | `description.zig:182` | `subagents/start` | 3 / 36 | **keep** |
| `subagent.summarize{}` | `subagent.zig:30`; `codemode.zig:5116` | `help.zig:11` | `SUBAGENT_TOOL`; `input_check.zig:36` | `coordination.zig:1593` | Absent from `description.zig:182` | `subagents/start` | 1 / 22 | **keep** |
| `subagent.specialist{}` | `subagent.zig:31`; `codemode.zig:5117` | `help.zig:11` | `SUBAGENT_TOOL`; `input_check.zig:37` | `coordination.zig:1593` | `description.zig:182` | `subagents/start` | 10 / 26 | **keep** |
| `subagent.list{}` | `subagent.zig:32`; `codemode.zig:5126` | `help.zig:15` | Helper `.subagent_list` (`helpers.zig:124`) | `coordination.zig:460,5479` | `description.zig:184`; `guide.zig:201` | `subagents/list` (`methods.zig:91`) | 34 / 91 | **keep** |
| `subagent.status{}` | `subagent.zig:33`; `codemode.zig:5127` | `help.zig:15,18-21` | Helper `.subagent_status` (`helpers.zig:125`) | `coordination.zig:466,4887` | `description.zig:184` | `subagents/list` | 250 / 104 | **keep** (coordinate with sibling read-helper lane on overlap with `query{from="runs"}`) |
| `subagent.msg{}` | `subagent.zig:34`; `codemode.zig:5128` (aliases `msg`) | `help.zig:16` | `"msg"` tool (`tools.zig:231`) | `coordination.zig:977` | `description.zig:184` | `mail/*` (`methods.zig:102-104`) | 9 / 6 | **keep** (canonical mail call) |
| `subagent.cancel{}` | `subagent.zig:35`; `codemode.zig:5129` | `help.zig:16` | Helper `.subagent_cancel` (`helpers.zig:126`) | `coordination.zig:467,4954` | `description.zig:184`; `guide.zig:198` | `subagents/cancel` (`methods.zig:95`) | 12 / 26 | **keep** |
| `subagent.wait{}` | `subagent.zig:36`; `codemode.zig:5130` | `help.zig:16,30-33` | Helper `.subagent_wait` (`helpers.zig:127`) | `coordination.zig:468,2306` | `description.zig:184`; `guide.zig:198` | — | 7 / 41 | **keep** (extend cleanly for `mail=true` without requiring `ids` if bare `wait{}` retires) |
| `subagent.handoff{}` | `subagent.zig:37`; `codemode.zig:5131` | `help.zig:16,22-25` | Helper `.subagent_handoff` (`helpers.zig:128`) | `coordination.zig:469,5017` | `description.zig:184`; `guide.zig:210` | `subagents/resume`, `subagents/set_model`, `x-ymir/subagents/limits` (`methods.zig:93,97,174`) | 14 / 34 | **keep** (read packet + model/effort/limit/give/restart) |
| `subagent.cleanup{}` | `subagent.zig:38`; `codemode.zig:5132` (conflict: also in `input_check.zig:42` `StartVerb`!) | `help.zig:17,26-29` | Helper `.subagent_cleanup` (`helpers.zig:129`) | `coordination.zig:470,5211` | `description.zig:184`; `guide.zig:211` | `x-ymir/subagents/cleanup`, `subagents/discard` (`methods.zig:96,172`) | 93 / 51 | **keep as host management verb** (remove `.cleanup` from `input_check.zig:42` `StartVerb`) |
| `subagent.integrate{}` | **Missing** from `subagent.zig:22-39` & `codemode.zig:5109` | Absent | In `input_check.zig:38` & `run.zig:695` (`TaskKind.integrate`) | Not wired | Absent | `subagents/start` | 0 / 0 | **add** (wire `Verb.integrate`, result schema, codemode binding) |
| `subagent.rework{}` | **Missing** from `subagent.zig`, `run.zig`, `codemode.zig` | Absent | In `input_check.zig:39` & `workflow/journal.zig:24` | Not wired | Absent | `subagents/start` | 0 / 0 | **add** (wire `TaskKind.rework`, `Verb.rework`, typed rework result; see Open Question 5) |
| `subagent.repro{}` | **Missing** from `subagent.zig`, `run.zig`, `codemode.zig` | Absent | In `input_check.zig:40` | Not wired | Absent | `subagents/start` | 0 / 0 | **add** (wire `TaskKind.repro`, `Verb.repro`, typed repro result) |
| `subagent.bench{}` | **Missing** from `subagent.zig`, `run.zig`, `codemode.zig` | Absent | In `input_check.zig:41` | Not wired | Absent | `subagents/start` | 0 / 0 | **add** (wire `TaskKind.bench`, `Verb.bench`, typed bench result) |
| `subagent.extract{schema}` | **Missing** everywhere | Absent | Absent | Absent | Absent | `subagents/start` | 0 / 0 | **add** (structured extraction validated against caller `schema` at `done{}`) |
| `subagent.ask{options}` | **Missing** everywhere | Absent | Absent | Absent | Absent | `request/dialog` (`methods.zig:114`) | 0 / 0 | **add** (structured choice/approval escalation replacing `ask_user` and `approval`) |
| `subagent.subagent{}`, `subagent.reviewer{}`, `subagent.worker{}` | `subagent`/`reviewer` removed (`route.zig:139,153-155`); `worker` missing from `RemovedCall` | Absent | Absent | None | None | — | `worker` 3 / 0; `reviewer` 2 / 0; `subagent` 0 / 0 | **delete** (add `subagent.worker` to `route.zig:parse_subagent_field`) |

### 3.3 `agent.*` Verbs

| Verb | Codemode helper (`codemode.zig:5141-5157`) | `help.zig` `SIGNATURES` | Tool list (`subagent/tools.zig`) | Handler (`coordination.zig`) | Prompts & role texts | Wire method | 14d usage (main / sub) | Fate |
|---|---|---|---|---|---|---|---|---|
| `agent.summarize{}` | `codemode.zig:5146,5227` (`AgentVerb.summarize`) | `help.zig:34-36` | No native `agent` tool; borrows `subagent` tool | `coordination.zig:1593` | Absent from `description.zig:190` | `subagents/start` | 3 / 38 | **keep** (back with native `agent` tool; document in `description.zig`) |
| `agent.orchestrator{goal=}` | `codemode.zig:5147,5239` (`AgentVerb.orchestrator`) | `help.zig:37-38` | No native `agent` tool; borrows `subagent` tool | `coordination.zig:1593` | `prompt.zig:72`; absent from `description.zig:190` | `subagents/start` | 15 / 32 | **keep** (back with native `agent` tool; document in `description.zig`) |
| `agent.oracle{question=}` | `codemode.zig:5148` (reads unlisted `consult` tool) | `help.zig:39-40` | Unlisted `"consult"` (`tools.zig:247-257`) | `coordination.zig:1232`; `tools.zig:739-746` | `description.zig:190` | `x-ymir/oracle` (`methods.zig:133`, served `.none`) | 15 / 43 | **keep** (back with native `agent` tool; delete internal `"consult"` dependency) |
| `agent.status{}` | `codemode.zig:5150` (aliases `subagent_list`) | `help.zig:41-42` | Helper `.subagent_list` | `coordination.zig:460,5479` | `description.zig:191` | `subagents/list` | 253 / 130 | **keep** (split `CoordCall.agent_read` so subagents are not refused read-only status) |

### 3.4 `workflow.*` Verbs and Sandbox Globals

| Call | Codemode helper (`helpers.zig:889-905`) | `help.zig` `SIGNATURES` | Tool list (`subagent/tools.zig`) | Handler (`coordination.zig`) | Prompts & role texts | Wire method | 14d usage (main / sub) | Fate |
|---|---|---|---|---|---|---|---|---|
| `workflow.start{}` | `helpers.zig:892` (`lua_workflow_start`) | `help.zig:339,344-347` | Listed `"workflow"` (`tools.zig:309-335`) | `coordination.zig:12460,12494` | `description.zig:185`; `guide.zig:189-192` | — | 12 / 37 | **keep** (main async form; supports `inline=true`) |
| `workflow.run{}` | `helpers.zig:895` (`lua_workflow_run`) | `help.zig:340,348-354` | Listed `"workflow"` (`tools.zig:309-335`) | `coordination.zig:12460,12494` | `description.zig:185`; `roles/orchestrator.txt:1` | — | 14 / 135 | **keep** (orchestrator durable form; `inline=true` for main/orchestrator) |
| `workflow.resume{}` | `helpers.zig:898` (`lua_workflow_resume`) | `help.zig:342,355-356` | Listed `"workflow"` (`tools.zig:309-335`) | `coordination.zig:12460` | `description.zig:185` | — | 2 / 42 | **keep** |
| `workflow.patch{}` | `helpers.zig:901` (`lua_workflow_patch`) | `help.zig:343` (no dedicated key like `workflow.resume`) | Listed `"workflow"` (`tools.zig:309-335`) | `coordination.zig:12460` | `description.zig:185` | — | 4 / 30 | **keep** (add dedicated `workflow.patch` key in `help.zig`) |
| Workflow sandbox globals (`subagent.start`, `wait`, `sleep`, `decide`, `state.mail`, pluggable verbs) | `workflow/runtime.zig:1371-1393` (`setup_env`) | Absent | Workflow Lua sandbox only | `workflow/runtime.zig`; `workflow/native.zig` | `guide.zig:191` shows `subagent.%s{}` inside workflow code | — | Runs inside 65 workflow runs | **keep & align** (ensure workflow sandbox exposes `subagent.<verb>{}` matching `journal.Verb` at `workflow/journal.zig:16-35`, not only `subagent.start`) |

### 3.5 Wire Methods (Client/Host Boundary)

Client-facing wire RPCs in `server/src/wire/methods.zig:91-176` (`subagents/list`, `subagents/start`, `subagents/resume`, `subagents/pause`, `subagents/cancel`, `subagents/discard`, `subagents/set_model`, `plan/read`, `inbox/list`, `inbox/release`, `mail/send`, `mail/call`, `mail/reply`, `participants/list`, `request/approval`, `request/dialog`, `request/respond`, `x-ymir/continuation`, `x-ymir/oracle`, `x-ymir/backlog/*`, `x-ymir/subagents/cleanup`, `x-ymir/subagents/limits`, `x-ymir/worktree/create`) serve TUI and GUI clients, not model tool calls. They stay untouched in this plan so no client breaks. Any wire rename is a separate cross-client effort.

---

## 4. Reconciling Queue Gaps Against HEAD (`b06852297`)

Several items recorded in the earlier queue have already landed; others remain open or half-wired:

1. **`agent.orchestrator{goal=}`, `agent.oracle{question=}`, `agent.status{}`:**
   - *Queue note:* missing; `agent.*` had only `summarize` around `codemode.zig:4680`.
   - *Actual state at `b06852297`:* **All four exist** in `server/src/codemode/codemode.zig:5141-5157` (`setup_agent`, `AgentVerb`) and `server/src/codemode/help.zig:34-42`.
   - *Remaining gaps:*
     - No native `agent` tool exists in `server/src/subagent/tools.zig:214-396`. `agent.oracle` dispatches through the unlisted `consult` tool (`codemode.zig:5148`), `agent.orchestrator` and `agent.summarize` dispatch through `subagent`, and `agent.status` aliases `subagent_list`.
     - `server/src/codemode/description.zig:179-191` (`TAIL`) names `agent.oracle` and `agent.status`, but omits `agent.orchestrator` (only in `prompt.zig:72`) and `agent.summarize`.
     - `server/src/subagent/route.zig:33,374` groups every `agent.*` call under one `.agent` `CoordCall` (`starts() == true`), which blocks read-only `agent.status{}` on subagents and reviewers.
2. **Missing `subagent.*` verbs (`integrate`, `rework`, `repro`, `bench`, `cleanup`, `extract{schema}`, `ask{options}`):**
   - `server/src/subagent/input_check.zig:28-43` (`StartVerb`) already defines `integrate`, `rework`, `repro`, `bench`, and `cleanup`.
   - `server/src/subagent/run.zig:688-698` (`TaskKind`) has `integrate`, but lacks `rework`, `repro`, `bench`, `extract`, and `ask`.
   - `server/src/subagent/subagent.zig:22-39` (`Verb`) and `server/src/codemode/codemode.zig:5106-5135` (`setup_subagent`) expose none of `integrate`, `rework`, `repro`, `bench`, `extract`, or `ask`.
   - `cleanup` has an enum split: it is a live management verb (`subagent.zig:38`, `codemode.zig:5132` -> `coordination.zig:5211`), yet `input_check.zig:42` also lists it as a `StartVerb`.
3. **Model-visible `"supervisor"` and `"sup:"` remnants:**
   - The word `"supervisor"` is already gone from `help.zig`, `prompt.zig` (replaces `system_main.txt`), and `description.zig` (replaces `description_main.txt`). `msg{}` now defaults to `"orchestrator"` (`server/src/runner/coordination.zig:997`; `server/src/subagent/tools.zig:625-632`). Only legacy DB decode aliases remain (`server/src/subagent/run.zig:410,670`).
   - **However, `"sup:<session>"` still reaches models** in:
     - `server/src/codemode/help.zig:77,204,212` (`me()`, `parent()`, `siblings()` signatures);
     - `server/src/runner/coordination.zig:142,1084,4228,5828,11499` (`me()` returns `id="sup:<session>"` and text `msg to="sup:<session>" reaches it`; steer headers print `[ymir steer from sup:<session>]`);
     - `server/src/subagent/actor.zig:62` (`SESSION_PREFIX = "sup:"`), `handoff.zig:257`, `housekeeping.zig:398,846`, `query.zig:2265,2284,2333,2343,3700`, `scheduler.zig:1725,2115`, `tools.zig:636,2336,4338`, and `docs/how-ymir-works.md:780,880`.
   - Additional stale texts still visible to models:
     - `server/src/subagent/tools.zig:399-403` (`COORD_DESCRIPTION` names `start{}`; `COORD_SCHEMA` enum includes `"start"`), mirrored in `server/src/runner/coordination.zig:649,654`.
     - `server/src/agent/roles/orchestrator.txt:7` still says `reviewer (kind="review")` instead of `subagent.review{of=...}`.
     - `server/src/subagent/tools.zig:4687-4714` (`CoordCatalog.init`) leaves `subagent`, `plan`, `msg`, `workflow`, `claim`, `decisions`, `approval`, `ask_user`, and `coord` listed for all roles in `all` tools mode instead of filtering by `coordinator.caller.role`.
4. **Three meanings of `"handoff"`:**
   - `subagent.handoff{id=, ...}` (**live**): deterministic host packet builder (`server/src/subagent/handoff.zig`) plus runtime control (`model`, `effort`, `limit`, `give`, `restart`). Pinned in `help.zig:22-25` and `coordination.zig:25483`.
   - Bare `handoff{of=}` (**leftover**): removed from `SIGNATURES` (`coordination.zig:25482`) and refused pre-run (`route.zig:91,173`), but an unlisted `"handoff"` tool entry remains in `server/src/subagent/tools.zig:279-287,727-737`.
   - Evidence handoff `query={{clone=r.qid}}` (**live, distinct concept**): passes a stored `query{}` / `grep{}` result handle into a new subagent start (`description.zig:84,176`; `prompt.zig:81`). Keep both live concepts clearly named: "handoff packet" (`subagent.handoff{}`) vs "evidence clone" (`query={{clone=r.qid}}`).

---

## 5. Proposal Analysis: Single `subagent{task, role?}` vs Fixed Task Verbs

One proposal to weigh is replacing fixed task verbs (`subagent.code{}`, `subagent.fix{}`, `subagent.review{}`, ...) with a single call `subagent{task, role?}` (matching the minimal pattern used by the reference agent).

| Criterion | Single `subagent{task, role?}` | Fixed task verbs `subagent.<verb>{}` (codemode) + single native `subagent` tool |
|---|---|---|
| **Input validation (C2/C8/C9)** | One flat schema forces `of`, `accept`, `checks`, `schema`, `options`, and `name` to be optional; models omit `of=` on reviews or `accept=` on code tasks and only fail at runtime if prose heuristics catch it. | Each verb owns a strict closed schema (`input_check.zig:49-62`): `review`/`eval` require `of=`; `code`/`fix`/`docs`/`repro`/`bench` require `accept=`; `specialist` requires `name=`. Refusals name the exact call form. |
| **Typed `done{}` results (G3)** | `role` alone (`subagent` vs `reviewer`) cannot distinguish `code` (needs `commit`, `files`, `tests`, `checks`) from `investigate` (needs `findings`) or `design` (needs `slices`). You must either drop typed results or add a second `kind=` enum, recreating the old `role`+`kind` confusion. | Verb derives both `SubagentRole` and `TaskKind` in one exhaustive enum switch (`subagent.zig:41-63`), locking in the exact typed `done{}` result schema and role prompt deterministically. |
| **Inline stages (`inline=true`)** | Caller must still pass a stage kind to get the right checklist and `deliver{}` contract. | `subagent.<verb>{inline=true, ...}` returns that verb's exact checklist and `deliver{verb=...}` schema with zero extra parameters. |
| **Token cost and prompt size** | Shorter signature line (saves ~45 tokens in `description.zig:TAIL`). | Slightly longer `TAIL` line (~45 tokens), but avoids multi-turn schema retry loops when models guess wrong combinations of `role` + `kind` + fields. |
| **Native tool compatibility** | One tool schema. | Already one native JSON tool schema (`SUBAGENT_TOOL` in `subagent.zig:108-128`) at the wire/catalog boundary; dotted verbs exist only in codemode Lua. |
| **Binding user decision** | Conflicts with `names-follow-the-market` ("subagents start by task verb ... each with a typed input and a typed result that `done{}` must fill; the role comes from the verb"). | Matches every binding decision (`coordination-surface`, `surface-constraints`, `surface-goals`, `names-follow-the-market`). |

**Recommendation:** **Keep fixed task verbs (`subagent.<verb>{}`) in codemode, backed by one native `subagent` tool schema at the catalog boundary.** Guard against verb bloat with a strict rule: add a verb only when it owns a distinct input schema or a distinct typed `done{}` result schema (never add synonym verbs like `refactor` or `explore`, and keep `cleanup` as a host management verb rather than a spawned subagent).

---

## 6. Target Surface and Per-Role Host Matrix

### 6.1 Final Model-Facing Coordination Surface

- **`workflow.*`:** `workflow.start{}` (main, async, `inline?`), `workflow.run{}` (orchestrator, durable; main/orchestrator when `inline=true`), `workflow.resume{ref}`, `workflow.patch{run, code}`.
- **`agent.*`:** `agent.orchestrator{goal, accept, limits?, query|query_skip}`, `agent.oracle{question, handoff?, context?, model?}`, `agent.summarize{of, since?, audience?}`, `agent.status{}`.
- **`subagent.*`:**
  - Start verbs (all support `inline=true` except `specialist`): `code`, `fix`, `investigate`, `design`, `docs`, `review`, `eval`, `summarize`, `specialist`, `integrate`, `rework`, `repro`, `bench`, `extract`, `ask`.
  - Management verbs: `list`, `status`, `msg`, `cancel`, `wait`, `handoff`, `cleanup`, `changes`.
- **Host-checked completion verbs (kept outside namespaces per `surface-constraints`):** `done{status, summary, checks?, result?}`, `deliver{verb, status, summary?, checks?, result?}`.
- **Non-coordination workspace primitives (untouched by coordination cut):** `claim{}` (file-edit lock), `lesson{}` (project knowledge write).

### 6.2 Per-Role Enforcement Matrix (Host Catalog + Route Gate)

| Role | `workflow.start` | `workflow.run` | `workflow.run(inline)` | `agent.orchestrator/oracle/summarize` | `agent.status` | `subagent.<start>` | `subagent.<start>(inline)` | `subagent.<manage>` | `done{}` / `deliver{}` |
|---|---|---|---|---|---|---|---|---|---|
| `main` | allow | refuse (C7) | allow | allow | allow | allow | allow | allow | `deliver{}` only |
| `orchestrator` | refuse (C7) | allow | allow | refuse (main only) | allow | refuse outside workflow (C5) | allow | allow | both |
| `workflow` | refuse | refuse | refuse | refuse | allow | allow (journaled) | allow (inline actor) | allow | `deliver{}` (inline actor) |
| `subagent`, `reviewer`, `specialist` | refuse | refuse | refuse | refuse | allow (read-only) | refuse (C6) | refuse (C6) | `msg`/`wait` only | `done{}` only |
| `oracle`, `consultant` | refuse | refuse | refuse | refuse | allow (read-only) | refuse (C6) | refuse (C6) | `msg`/`wait` only | `done{}` / `deliver{}` (oracle) |

---

## 7. Ordered Implementation Slices

**Ordering invariant:** No slice leaves a dangling name in any prompt, help text, guide hint, or tool schema.
1. **Slices CS-1 through CS-4 (host additive + dual-read):** add the native `agent` tool, per-role catalog gating, missing `subagent.*` verbs, `subagent.changes`, and `session:` address dual-read. Zero model-visible prompt cuts yet.
2. **Slices CS-5 through CS-8 (model-visible text, one change per bench v4 arm):** update `help.zig`, `description.zig`, role `.txt` prompts, and `guide.zig`, one text surface per slice, each gated by bench v4 (A/B, 5 runs).
3. **Slices CS-9 through CS-10 (deletion and final cleanup):** delete retired bare globals and standalone tools, add pre-run `RemovedCall` refusals, and clean internal metadata and docs.

Every slice is one lane and must pass `zig build check`, `zig build verify_table -Dbase=main`, its named `-Dfilter` tests, `zig build diff_lint -Dbase=main`, `zig fmt`, and `zig build doc_check` (when docs change).

---

### Slice CS-1: Native `agent` tool, per-role catalog gating, and `CoordCall.agent_read` split

- **Goal:** Give `agent.*` its own native tool schema, hide disallowed coordination tools per role in `CoordCatalog`, and allow read-only `agent.status{}` without opening `agent.orchestrator{}` to subagents.
- **Files:**
  - `server/src/subagent/subagent.zig` (add `AGENT_TOOL` schema alongside `SUBAGENT_TOOL:108-128`)
  - `server/src/subagent/tools.zig` (`Name:101-121`, `TOOLS:214-396`, `dispatch:695-789`, `CoordCatalog.init:4687-4714`)
  - `server/src/subagent/route.zig` (split `CoordCall.agent:33` into `agent_start` and `agent_read`)
  - `server/src/codemode/codemode.zig` (`setup_agent:5141-5157` routes `agent.*` through native `agent` tool instead of `consult`/`subagent`)
  - `server/src/runner/coordination.zig` (`owner_helper_call:430-514`)
- **Estimated diff:** `-45 / +180` lines.
- **Red-first tests:**
  - `subagent/route.zig`: `"route: agent_read allowed for subagent/reviewer while agent_start is main-only"`
  - `subagent/tools_test.zig`: `"coord catalog: subagent and reviewer omit subagent and workflow tools"`
  - `codemode/codemode_test.zig`: `"agent.oracle routes through native agent tool, not consult"`
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="route:|coord catalog:|agent\\.oracle"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):** None (native `agent` tool mirrors existing `help.zig:34-42` wording; no prompt or `description.zig` change).
- **Bench arm:** None (no model-visible prompt or description text change).

---

### Slice CS-2: Wire `subagent.integrate`, `rework`, `repro`, `bench` and fix `cleanup` verb conflict

- **Goal:** Finish wiring the four start verbs already declared in `input_check.zig:38-41`, give each a `TaskKind` and typed `done{}`/`deliver{}` result contract, and remove `.cleanup` from `input_check.zig:StartVerb` so `subagent.cleanup{}` stays a deterministic host management verb.
- **Files:**
  - `server/src/subagent/run.zig` (`TaskKind:688-698`: add `rework`, `repro`, `bench`)
  - `server/src/subagent/result.zig` (typed structs, validation, and fx2/line rendering for `integrate`, `rework`, `repro`, `bench`)
  - `server/src/subagent/subagent.zig` (`Verb:22-64`: add `integrate`, `rework`, `repro`, `bench`)
  - `server/src/subagent/input_check.zig` (`StartVerb:28-70`: remove `.cleanup`)
  - `server/src/codemode/codemode.zig` (`setup_subagent:5103-5137`: bind the four verbs)
  - `server/src/workflow/journal.zig` (`Verb:16-35`: add `repro`, `bench`) and `server/src/workflow/runtime.zig` (`setup_env:1371-1374`: bind `subagent.<verb>` table inside workflow scripts)
  - `server/src/runner/coordination.zig` (`deliver:6501` accepts the four new inline verbs)
- **Estimated diff:** `-30 / +340` lines.
- **Red-first tests:**
  - `subagent/input_check.zig`: `"input check: integrate/rework/repro/bench enforce required fields; cleanup is not a start verb"`
  - `subagent/result.zig`: `"result: integrate, rework, repro, and bench validate and render typed pass payloads"`
  - `codemode/codemode_test.zig`: `"subagent.integrate/rework/repro/bench bind in Lua and support inline=true"`
  - `workflow/workflow_test.zig`: `"workflow sandbox: subagent.rework and subagent.integrate journal cleanly"`
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="input check:|result:|subagent\\.integrate|workflow sandbox:"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):** None (help and description updates happen in Slices CS-5 and CS-6).
- **Bench arm:** None (additive backend code only).

---

### Slice CS-3: Add `subagent.extract{schema}`, `subagent.ask{options}`, `subagent.changes{}`, and `subagent.wait{mail=true}`

- **Goal:** Add the remaining approved `subagent.*` verbs so every coordination capability exists under `workflow.*`, `agent.*`, or `subagent.*` before any bare global is removed.
- **Files:**
  - `server/src/subagent/run.zig` (`TaskKind`: add `extract`)
  - `server/src/subagent/subagent.zig` (`Verb`: add `extract`, `ask`, `changes`)
  - `server/src/subagent/input_check.zig` (`StartVerb`: add `extract` requiring `schema`)
  - `server/src/subagent/result.zig` (`Extract` validated against caller JSON schema at `done{}`)
  - `server/src/codemode/helpers.zig` (`Helper`: add `.subagent_ask`, `.subagent_changes`)
  - `server/src/codemode/codemode.zig` (`setup_subagent:5103-5137`: bind `extract`, `ask`, `changes`; allow `subagent.wait{mail=true}` without `ids`)
  - `server/src/runner/coordination.zig` (`owner_helper_call:430-514`, `wait_subagents:2306`, `ask_user:8218` shared by `subagent.ask`)
- **Estimated diff:** `-25 / +320` lines.
- **Red-first tests:**
  - `subagent/result.zig`: `"result: extract validates done{} data against caller schema and rejects missing keys"`
  - `runner/coordination.zig`: `"subagent.ask validates options and routes through ask_card dialog"`
  - `runner/coordination.zig`: `"subagent.changes advances per-reader cursor identically to changes{}"`
  - `codemode/codemode_test.zig`: `"subagent.wait{mail=true} waits for mail without ids"`
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="result: extract|subagent\\.ask|subagent\\.changes|subagent\\.wait\\{mail=true\\}"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):** None (additive code only).
- **Bench arm:** None.

---

### Slice CS-4: Replace model-visible `"sup:<session>"` with `"session:<id>"` (dual-read in DB)

- **Goal:** Remove the last legacy `"sup:"` prefix from model-visible outputs (`me()`, `parent()`, steer headers, and mail notices) while decoding historical `"sup:"` DB rows seamlessly.
- **Files:**
  - `server/src/subagent/actor.zig` (`SESSION_PREFIX:62` -> `"session:"`, plus `LEGACY_SESSION_PREFIX = "sup:"` and helper `strip_session_prefix`)
  - `server/src/runner/coordination.zig` (`msg_recipient:1084`, `runs_of:4228`, `is_ancestor_of:5828`, `mail_who:11499`)
  - `server/src/subagent/handoff.zig:257`, `housekeeping.zig:398,846`, `info.zig:320`, `query.zig:2265,2284,2333,2343,3700`, `scheduler.zig:1725,2115`, `runner/process.zig:300,314`
- **Estimated diff:** `-60 / +90` lines.
- **Red-first tests:**
  - `runner/coordination.zig`: `"runner coordination: me() returns session:<id> and msg accepts both session: and legacy sup:"`
  - `subagent/query.zig`: `"subagent query: session_of_actor decodes both session: and legacy sup: rows"`
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="session:<id>|session_of_actor|sup:"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):**
  - `me()` text output (`coordination.zig:4228`):
    - `old`: `sup:<session> (main) · session · this session; msg to="sup:<session>" reaches it`
    - `new`: `session:<session> (main) · session · this session; subagent.msg{to="session:<session>", ...} reaches it`
- **Bench arm:** **Arm B1 (bench v4, A/B, 5 runs):** baseline vs `session:<id>` output change only (check that subagent replies and `msg{to=parent().id}` calls stay at 0 delivery failures; land only if not worse).

---

### Slice CS-5: Update `help.zig` `SIGNATURES` and `capability_search.zig` (Text Arm B2)

- **Goal:** Teach only `workflow.*`, `agent.*`, `subagent.*`, `done{}`, and `deliver{}` in `signature()` / `help()`, add the new verbs (`integrate`, `rework`, `repro`, `bench`, `extract`, `ask`, `changes`, `workflow.patch`), and remove `plan`, bare `changes`, and `sup:` from `help.zig`.
- **Files:**
  - `server/src/codemode/help.zig` (`SIGNATURES:6-81,202-216,339-356`)
  - `server/src/codemode/capability_search.zig` (coordination entries)
  - `server/src/codemode/testdata/codemode_text/golden.jsonl` (updated in same commit per `docs/architecture/model-text.md`)
- **Estimated diff:** `-55 / +75` lines.
- **Red-first tests:**
  - `codemode/help.zig`: `"help signatures: no sup: prefix, no plan signature, all approved subagent/agent/workflow verbs present"`
  - `runner/codemode_text_golden_test.zig`: updated goldens pass.
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="help signatures:|codemode_text_golden"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):**
  - `help.zig:6-9` (`"plan"`):
    - `old`: `"plan{step:integer, state?, brief?} -> {text}: changes a step ... Several steps: workflow.start{} (main) or workflow.run{} (orchestrator)."`
    - `new`: *(deleted from `SIGNATURES`; `help("plan")` matches `workflow`)*
  - `help.zig:10-17` (`"subagent"`):
    - `old`: `"subagent.code{} | .fix{} | .investigate{} | .design{} | .docs{} | .review{of=} | .eval{of=} | .summarize{of=, since?} | .specialist{name=} -> {run:string, role:string, text}: ... Management: subagent.list{}, .status{...}, .msg{}, .cancel{id}, .wait{ids}, .handoff{...}, .cleanup{...}."`
    - `new`: `"subagent.code{} | .fix{} | .investigate{} | .design{} | .docs{} | .review{of=} | .eval{of=} | .summarize{of=, since?} | .specialist{name=} | .integrate{of=} | .rework{of=} | .repro{} | .bench{} | .extract{schema=} | .ask{options=} -> {run:string, role:string, text}: starts a subagent with role derived from the verb (inline=true returns the stage checklist and pass schema without starting). Management: subagent.list{}, .status{id?, activity?, brief?, minutes?}, .msg{}, .cancel{id}, .wait{ids?, mail?}, .handoff{id, model?|effort?|limit?|give?|restart?}, .cleanup{ids?|filters?, dry?, expect?, discard?}, .changes{since?, limit?}."`
  - `help.zig:77,204,212` (`"me"`, `"parent"`, `"siblings"`):
    - `old`: `in a main session {id="sup:<session>", name="main", state="session", kind="session"}`
    - `new`: `in a main session {id="session:<session>", name="main", state="session", kind="session"}`
  - `help.zig:339-356`: add `"workflow.patch"` signature key.
- **Bench arm:** **Arm B2 (bench v4, A/B, 5 runs):** `help.zig` `SIGNATURES` + `capability_search.zig` only. Land only if first-delivery correctness, rounds, calls, cost, and time are not worse.

---

### Slice CS-6: Update `description.zig` coordination `TAIL` and `SUBAGENT_TAIL` (Text Arm B3)

- **Goal:** Remove `plan{}` and bare `msg{}`/`wait{}`/`decisions`/`ask_user` from the codemode tool description and surface the complete `workflow.*` / `agent.*` / `subagent.*` route cleanly without cutting teaching text.
- **Files:**
  - `server/src/codemode/description.zig` (`TAIL:179-191`, `SUBAGENT_TAIL:193-199`)
  - `server/src/runner/testdata/model_request/*.json.txt` (updated in same commit)
- **Estimated diff:** `-20 / +24` lines (plus request golden updates).
- **Red-first tests:**
  - `codemode/description.zig`: `"description: TAIL and SUBAGENT_TAIL name only workflow.*, agent.*, subagent.*, done{}, deliver{}"`
  - `runner/process.zig` model request golden tests.
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="description:|model_request"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):**
  - `description.zig:179-191` (`TAIL`):
    - `old`:
      ```text
      Coordination (implicit run/plan/step/parent): plan{step=N,state=?,brief=?}; plan{}. subagent.code|fix|investigate|design|docs|review{of=}|eval{of=}|specialist{name=} -> {run,role,text} (inline=true: checklist+schema); subagent.list|status|msg|cancel|wait|handoff|cleanup.
      workflow.start (main: async)|run (orchestrator)|resume|patch; inline=true: deliver{} ends each stage (signature("workflow")).
      done{status=pass|issues|blocked,summary,checks={{cmd,exit}|{n,pass}}}: ends your work. deliver{verb,status,summary,checks?,result?}: ends inline stage.
      msg{to?=parent,text,call?,reply?,urgent?} (ended child: resumes); wait{mail=true}. Reads: query{from="steps"|"runs"|"mail"|...}; agent.oracle{question,handoff}, agent.status{}, decisions, ask_user; checkpoint/rewind act after script.
      ```
    - `new`:
      ```text
      Coordination (implicit run/parent): workflow.start (main: async)|run (orchestrator)|resume|patch; inline=true: deliver{} ends each stage (signature("workflow")).
      agent.orchestrator{goal,accept}|oracle{question,handoff}|summarize{of}|status{}.
      subagent.code|fix|investigate|design|docs|review{of=}|eval{of=}|rework{of=}|integrate{of=}|repro|bench|extract{schema=}|ask{options=}|specialist{name=} -> {run,role,text} (inline=true: checklist+schema); subagent.list|status|msg|cancel|wait|handoff|cleanup|changes.
      done{status=pass|issues|blocked,summary,checks={{cmd,exit}|{n,pass}}}: ends your work. deliver{verb,status,summary,checks?,result?}: ends inline stage.
      Reads: query{from="runs"|"mail"|"decisions"|"steps"|...}; checkpoint/rewind act after script.
      ```
  - `description.zig:193-199` (`SUBAGENT_TAIL`):
    - `old`:
      ```text
      Coordination (implicit run/plan/step/parent): plan{step=N,state=?,brief=?}; plan{}. done{status=pass|issues|blocked,summary,checks={{cmd,exit}|{n,pass}}}: ends your work. msg{to?=parent,text,call?,reply?,urgent?}; wait{mail=true}. Reads: query{from="steps"|"runs"|"mail"|...}; decisions, ask_user; checkpoint/rewind act after script.
      ```
    - `new`:
      ```text
      Coordination (implicit run/parent): done{status=pass|issues|blocked,summary,checks={{cmd,exit}|{n,pass}}}: ends your work. subagent.msg{to?=parent,text,call?,reply?,urgent?}; subagent.wait{mail=true}; subagent.ask{options=...}. Reads: query{from="runs"|"mail"|"decisions"|...}; checkpoint/rewind act after script.
      ```
- **Bench arm:** **Arm B3 (bench v4, A/B, 5 runs):** `description.zig` `TAIL`/`SUBAGENT_TAIL` only. Never cut teaching examples (`DELEGATE` lines `170-178` stay intact). Land only if bench v4 is not worse.

---

### Slice CS-7: Update role prompt texts (`roles/*.txt` and `prompt.zig`) (Text Arm B4)

- **Goal:** Fix stale call syntax in role prompts (`reviewer (kind="review")`, `msg`, `ask_user`) so role prompts match the exact target calls.
- **Files:**
  - `server/src/agent/roles/orchestrator.txt`
  - `server/src/agent/roles/oracle.txt`
  - `server/src/agent/roles/subagent.txt`
- **Estimated diff:** `-6 / +6` lines.
- **Red-first tests:**
  - `agent/prompt.zig`: `"prompt: role texts contain no kind=\"review\", ask_user, or legacy supervisor/worker terms"`
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="prompt:"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):**
  - `server/src/agent/roles/orchestrator.txt:7`:
    - `old`: `subagent -> the project's declared checks -> reviewer (kind="review") -> one rework of the same subagent -> re-review of blockers only -> integrate 1-2 slices`
    - `new`: `subagent.code/fix{} -> the project's declared checks -> subagent.review{of=} -> subagent.rework{of=} -> subagent.review{of=} (blockers only) -> subagent.integrate{of=}`
  - `server/src/agent/roles/oracle.txt:2`:
    - `old`: `Reply with msg reply for the call id. Escalate only genuine user scope or safety decisions with ask_user.`
    - `new`: `Reply with subagent.msg{reply=id, text=...}. Escalate only genuine user scope or safety decisions with subagent.ask{options=...}.`
  - `server/src/agent/roles/subagent.txt`: keep all autonomy and check teaching lines intact; update any bare `msg`/`wait` mentions only if present.
- **Bench arm:** **Arm B4 (bench v4, A/B, 5 runs):** role `.txt` prompt updates only. Land only if bench v4 is not worse.

---

### Slice CS-8: Update triggered route hints in `agent/guide.zig` (Text Arm B5)

- **Goal:** Remove stale `plan` and bare `wait{mail=true}` references from triggered guide hints so every JIT hint names the canonical `workflow.*` / `subagent.*` call.
- **Files:**
  - `server/src/agent/guide.zig` (`TEXT.delegate:175-180`, `TEXT.route_status:200-202`)
  - `server/src/agent/guide_test.zig`
- **Estimated diff:** `-12 / +12` lines.
- **Red-first tests:**
  - `agent/guide_test.zig`: `"guide: route_status names subagent.wait{mail=true} and delegate names workflow.start{}"`
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="guide:"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):**
  - `server/src/agent/guide.zig:175-180` (`.delegate`):
    - `old`: `"If you delegate steps of this plan: one script starts the subagents of the steps that can run now, and the turn can end after it; each report arrives as mail, so a status call or a wait returns nothing new. A failed start stops the script before the next one. Next time the plan goes in the same script: subagent.code takes the plan id."`
    - `new`: `"If you delegate multiple steps: put them in one workflow.start{} (main) or workflow.run{} (orchestrator) so the host checks each typed result and sends one completion mail; a status call or a wait before completion returns nothing new."`
  - `server/src/agent/guide.zig:200-202` (`.route_status`):
    - `old`: `"Each end arrives as mail with its typed result; a status call before that returns nothing new. subagent.list{} gives one row per subagent in one call; wait{mail=true} waits for the next end."`
    - `new`: `"Each end arrives as mail with its typed result; a status call before that returns nothing new. subagent.list{} gives one row per subagent in one call; subagent.wait{mail=true} waits for the next end."`
- **Bench arm:** **Arm B5 (bench v4, A/B, 5 runs):** `guide.zig` hint text changes only. Land only if bench v4 is not worse.

---

### Slice CS-9: Delete retired bare coordination globals and standalone tools; add `RemovedCall` refusals

- **Goal:** Enforce the final cut in the host now that zero prompts, help entries, or guide hints reference the retired names.
- **Files:**
  - `server/src/subagent/route.zig` (`RemovedCall:71-178`: add `worker`, `workers`, `worker_look`, `subagent_worker`, `changes`, `backlog`, `branch`, `request`, `commitment`, `decision`, `decisions`, `ask_user`, `approval`, `decide`, and full `plan` refusal; optionally bare `msg`/`wait` per Open Question 1)
  - `server/src/codemode/helpers.zig` (`COORDINATION:99-120`: remove `.plan`, `.changes`, `.decision`, `.decide`, `.backlog`, `.branch`, `.request`, `.commitment`, and bare `.msg`/`.wait` per Open Question 1)
  - `server/src/codemode/codemode.zig` (`setup:2610-2666`)
  - `server/src/subagent/tools.zig` (`TOOLS:214-396`: remove or unlist standalone `"plan"`, `"handoff"`, `"changes"`, `"consult"`, `"decisions"`, `"approval"`, `"ask_user"`, `"msg"`, `"wait"`)
  - `server/src/runner/coordination.zig` (`owner_helper_call:430-514` drops dead bare branches)
- **Estimated diff:** `-420 / +110` lines.
- **Red-first tests:**
  - `codemode/codemode_test.zig`: `"prerun: retired bare coordination calls refuse with no effect and name workflow/agent/subagent replacement"`
  - `subagent/tools_test.zig`: `"tools: listed coordination catalog exposes only workflow, agent, and subagent"`
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="prerun:|tools:|route:"`, `zig build diff_lint -Dbase=main`.
- **Model-visible text changes (`old -> new`):** Only pre-run refusal messages for newly removed calls (all follow existing `route.zig:148-177` format `<old>{} is removed. Use <new>{...}.`).
- **Bench arm:** None (no active prompt/description text change; refusal messages fire only on disallowed legacy calls).

---

### Slice CS-10: Clean internal `coord` metadata, testdata tables, and `docs/how-ymir-works.md`

- **Goal:** Remove remaining internal `"start"` / `"sup:"` leftovers from `coord`, testdata, and architecture docs.
- **Files:**
  - `server/src/subagent/tools.zig` (`COORD_DESCRIPTION:399`, `COORD_SCHEMA:401-403`: unlist `coord`, remove `"start"` enum)
  - `server/src/runner/coordination.zig` (`coord_tool:624-660`: remove `.start` verb)
  - `server/src/subagent/testdata/coordination_tools.tsv` (update golden tool table)
  - `docs/how-ymir-works.md` (section 7: update `sup:<session>` -> `session:<session>` and align coordination surface summary)
- **Estimated diff:** `-70 / +45` lines.
- **Red-first tests:**
  - `runner/coordination.zig`: `"runner coordination: coord refuses legacy start verb"`
  - `zig build doc_check` verifies all `docs/how-ymir-works.md` pointers and symbols.
- **Checks:** `zig build check`, `zig build verify_table -Dbase=main`, `zig build test -Dfilter="coord refuses"`, `zig build diff_lint -Dbase=main`, `zig build doc_check`.
- **Model-visible text changes (`old -> new`):** None (`coord` is unlisted internal data plumbing).
- **Bench arm:** None.

---

## 8. Open Questions for the User

1. **Bare `msg{}` and `wait{mail=true}` vs `subagent.msg{}` and `subagent.wait{mail=true}`:**
   In the last 14 days, bare `msg{}` appeared in 942 main scripts and 262 subagent scripts (plus 1,356 direct subagent `msg` calls), and `wait{}` appeared in 53 main and 1,120 subagent scripts, whereas `subagent.msg{}` appeared in only 9 / 6 scripts. Should Slice CS-9 delete bare `msg{}` and `wait{}` completely, or keep them as tiny mail primitives alongside `subagent.*`?
   - **Recommendation:** Route every prompt and signature to `subagent.msg{}` and `subagent.wait{mail=true}` in Slices CS-5 through CS-8 first, then delete bare `msg{}` and `wait{}` in Slice CS-9 **only if** Arms B3 and B4 show no increase in mail/wait retries on bench v4. If models still default to bare `msg{}` / `wait{mail=true}` reliably, keep only `subagent.msg{}` and `subagent.wait{}` with pre-run refusal on bare `msg{}` / `wait{}` so the surface is strictly three namespaces.

2. **Keep `done{}` and `deliver{}` bare, or move to `subagent.done{}` / `subagent.deliver{}`?**
   Both `done{}` (1,888 scripts in 14 days) and `deliver{}` (139 scripts) are explicitly named in the binding `surface-constraints` decision and are called at the end of every subagent run or inline stage.
   - **Recommendation:** Keep bare `done{}` and `deliver{}` as the two terminal lifecycle calls. Moving them under `subagent.*` adds friction on every run and conflicts with `deliver{}` being called by main and orchestrator inline workflows.

3. **Boundary for `claim{}` and `lesson{}`:**
   `claim{}` (892 scripts, 293 direct calls in 14 days) locks workspace paths before `edit{}`; `lesson{}` (247 scripts) writes project lessons. Are these workspace/memory primitives outside the coordination cut, or should `lesson{}` also move to `subagent.lesson{}` (per `names-follow-the-market`)?
   - **Recommendation:** Keep `claim{}` bare as a workspace edit primitive paired with `edit{}`. Keep `lesson{}` bare as a project-knowledge write helper (matching `query{from="lessons"}` for reads from the sibling lane), rather than scoping it under `subagent.*` where main sessions also write lessons.

4. **`subagent.cleanup{}`: host management verb only, never a spawned LLM subagent?**
   Today `subagent.cleanup{}` is a deterministic host management verb (`subagent.zig:38`, `coordination.zig:5211`), while `input_check.zig:42` also lists `.cleanup` inside `StartVerb`.
   - **Recommendation:** Keep `subagent.cleanup{}` strictly as a deterministic host management verb (per G1 and G3) and delete `.cleanup` from `input_check.zig:StartVerb` in Slice CS-2. Never spawn an LLM subagent to delete git worktrees.

5. **`subagent.rework{}`: dedicated start verb vs `subagent.handoff{restart=true}` / `subagent.msg{}`?**
   `names-follow-the-market` approved `rework` and `input_check.zig:39` declares it, while today orchestrators also resume ended children via `msg{to=id}` or `subagent.handoff{id=, restart=true}`.
   - **Recommendation:** Wire `subagent.rework{of=, task=, accept=}` in Slice CS-2 as a typed start verb (it enforces `of=` + `accept=` + typed rework result validation), and reserve `subagent.handoff{}` for runtime control (read packet, model/effort change, slot limit, give, restart).

6. **`sup:<session>` replacement format (`session:<id>` vs `"main"`):**
   `me()` and `parent()` still return `id="sup:<session>"` (`coordination.zig:4228`, `help.zig:77`).
   - **Recommendation:** Rename `"sup:<session>"` to `"session:<id>"` at the model boundary in Slice CS-4 while dual-reading legacy `"sup:"` rows in `project.db`. That keeps `me().id` and `parent().id` explicit and unambiguous when multiple sessions exist.
