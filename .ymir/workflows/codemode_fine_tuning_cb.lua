local BANNED = "gemini-4-carbon"
local MODES = { full = true, probe_only = true, verify_only = true }
local SUITES = { ymir = true, natural = true, edit = true, oss = true, replay = true }
local MAX_REWORK = 3

local function trim(s) return (string.match(s, "^%s*(.-)%s*$")) end
local function fail(msg) return { ok = false, output = msg } end
local function pick(v, default)
  if v == nil or v == "" then return default end
  return v
end

local function int_in(v, lo, hi)
  local n = tonumber(v)
  if n == nil or n < lo or n > hi or n ~= math.floor(n) then return nil end
  return math.tointeger(n)
end

local function ref_ok(v)
  if type(v) ~= "string" then return false end
  if string.find(v, "..", 1, true) then return false end
  return string.find(v, "^[%w_][%w%._/%-]*$") ~= nil
end

local function model_ok(v)
  if type(v) ~= "string" then return nil, "model must be a string" end
  local m = trim(v)
  if m == "" then return nil, "model must not be empty" end
  if string.find(string.lower(m), BANNED, 1, true) then
    return nil, "model must not be " .. BANNED .. " (lesson 427)"
  end
  if string.find(m, "[%s\"'`{}]") then return nil, "model contains forbidden characters" end
  return m
end

local function parse_suites(v)
  if type(v) ~= "string" then return nil, "eval_suites must be a comma-separated string" end
  local list, seen = {}, {}
  for part in string.gmatch(v, "[^,]+") do
    local s = string.lower(trim(part))
    if s ~= "" then
      if not SUITES[s] then
        return nil, "unknown eval suite '" .. s .. "' (allowed: ymir,natural,edit,oss,replay)"
      end
      if not seen[s] then
        seen[s] = true
        list[#list + 1] = s
      end
    end
  end
  if #list == 0 then return nil, "eval_suites must name at least one suite" end
  return list
end

local function parse_accept(v)
  if v == nil then return {} end
  if type(v) == "string" then
    if trim(v) == "" then return {} end
    return { v }
  end
  if type(v) ~= "table" then return nil, "accept must be a string or a list of strings" end
  local out = {}
  for i = 1, #v do
    if type(v[i]) ~= "string" then return nil, "accept entries must be strings" end
    if trim(v[i]) ~= "" then out[#out + 1] = v[i] end
  end
  return out
end

local function last_verdict(text)
  if type(text) ~= "string" then return nil end
  local v = nil
  for w in string.gmatch(text, "VERDICT:%s*(%u+)") do v = w end
  return v
end

local function outs(ctx) return ctx.outputs or {} end

local function common(ctx)
  local acc = "(none given)"
  if ctx.accept_text ~= "" then acc = ctx.accept_text end
  return table.concat({
    "GOAL: " .. ctx.goal,
    "CONTRACT: " .. ctx.header,
    "ACCEPTANCE: " .. acc,
    "Priority: CORRECTNESS > SPEED > TOKENS (lessons 409, 426). Never use " .. BANNED .. " (lesson 427). Never call Lua's string-conversion global in prompts, examples or scripts (lesson 414). No absolute or personal paths in tracked files. Never create worktrees by hand.",
  }, "\n")
end

local function build(ctx, parts)
  local all = { common(ctx) }
  for i = 1, #parts do all[#all + 1] = parts[i] end
  return table.concat(all, "\n\n")
end

local READONLY = [==[
READ-ONLY PROBE RULES:
- Do NOT inspect repository files, do NOT query any DBs, do NOT touch backlog or plan (ignore open backlog items and active plans in your system context), and do NOT execute generated scripts.
- Work SOLELY from the candidate reference in this brief.
- Finish in ONE single tool call: `return done{status="pass", checks={{cmd="read-only-probe", exit=0}}, summary=[=probe[...]=probe]}` (choose a raw-string tag that NEVER appears anywhere inside your summary text, and always include `checks={{cmd="read-only-probe", exit=0}}` so read-only probes never trip the host edit-attribution guard).]==]

local VERDICT_PASS = "End your done{} summary with one final line exactly: VERDICT: PASS or VERDICT: FAIL (nothing else on that line). Start the summary with a line: BRANCH: <branch name or HEAD>."

local BASELINE = [==[
PHASE 1b BASELINE MINE (read-only investigation; edit nothing).
1. Inventory the REAL surface in code first (ground truth, never memory): server/src/codemode/help.zig (signatures, ARGUMENTS, topics), surface.zig, static_check.zig, description.zig; every prompt layer (server/src/prompts/*.zon, .ymir/prompts/*.zon, prompts/hints.zig, prompts/coordination.zig); both VMs (codemode/codemode.zig and workflow/runtime.zig setup_env: which globals are registered or stripped).
2. Mine real errors and latency: recent runs, lessons topic codemode-fine-tuning, failed codemode messages per run (use of=, error=1), tool-result errors from run session.db via json_each (cells truncate at 4000B). Group failures by message: the same message in many tasks is ONE defect. Compare each failed call with the prompt text: if the text permits the call the runtime is wrong (plan P1205). Report script errors, model time (provider_ms) and our own execution time separately.
3. Run `zig build codemode_eval -- --prompt-stats` (Debug build) and record payload bytes per role projection. Then run a baseline snapshot BEFORE any edit: `zig build codemode_eval -- --suite natural --model <eval_suite_model from CONTRACT> --thinking medium --out <scratch dir>`.
4. Build candidate v0 = the current rendered reference (tool signatures, return shapes, helper contracts, 5-6 snippets). List which of the 11 edge-case dimensions are already probed and which are dark (nested JSON/JSONL, query pushdown and SQLite, large-codebase AST edits, unified git, data helpers, Lua 5.4 edges, HTTP/MCP, zero shell-out and verification, error recovery, coordination tools, delegation and workflows).
Call done{} with: surface inventory, mined failures grouped by message, --prompt-stats numbers, baseline snapshot numbers, the dark-dimension list, and v0 (verbatim, plus byte size).]==]

local Q_QUESTIONS = [==[
Answer every item with concrete quotes (no generalities), then call done{} with the answers:
1. Rank the top bloat sections and the top thinking-friction points (duplicate aliases, repeated meta-rules, verbose parameter prose, over-long recipes).
2. Line-by-line cut / keep / merge votes.
3. Which contracts, return keys or trap guards would be LOST or made ambiguous by those cuts (over-compression)?
4. Which synonyms force a choice that should be one canonical verb?
5. Anything ambiguous, awkward or bug-prone in the candidate.]==]

local SYNTH = [==[
PHASE 2 SYNTH (read-only; edit nothing). Merge the questionnaire answers into the NEXT candidate:
- Apply cuts only when no questionnaire respondent or probe finding shows a lost contract. Restore at once any micro-contract that made even one probe model guess a return key, drop a tagged raw string, or write a manual for loop.
- Teach ONE canonical verb per operation. Keep closed-world signatures (arg?, a|b, ->{...}) and empirically proven never-guards. Prefer a runtime fix over a prompt warning (3-bucket rule).
Call done{} with BOTH, inline in the summary (never in files):
(a) the complete candidate text for the next version (vN) with its byte size, and
(b) exactly 5 fresh, diverse, generalist, realistic tasks (not trivial one-liners; cover regressions from earlier rounds plus untested edge-case dimensions; label Task 1..Task 5).]==]

local PROBE = [==[
BLIND CODEGEN PROBE. The candidate reference and the 5 tasks are in the CANDIDATE block above.
Write the exact, minimal, idiomatic Lua codemode script you would send for EACH of the 5 tasks. In done{} put all 5 labeled Lua code blocks plus a short list of anything in the reference that felt ambiguous, awkward or bug-prone. If you must pass query_skip anywhere, use "pure read-only prompt codegen probe".]==]

local SCORE = [==[
PHASE 2 SCORING AND TRIAGE (independent; you may read the repo to verify against the REAL runtime). Grade every script from every model against the real runtime rules: correct API shape, zero syntax traps, zero deprecated calls (git.<verb>), zero manual loops where a helper or pushdown exists, zero shell-outs, zero Lua string-conversion global. Per model report four numbers: correctness (pass/fail per task), boilerplate (manual for loops and script bytes), relapses, distinct ambiguities flagged. The canary (sonnet-5-5 low) must score 100%.
Sort EVERY defect or ambiguity into: Bucket 1 runtime/API fix (preferred, cite file:line), Bucket 2 prompt/snippet fix (one surgical clause), Bucket 3 noise (ignore). Prefer the shorter candidate when correctness ties.
Call done{status="pass", verdict="approve", summary=...} (scoring itself succeeded; the final line drives routing) with the score table, the three bucket lists, and a final line exactly: VERDICT: CLEAN (all models 100% and no Bucket 1/2 items) or VERDICT: FINDINGS.]==]

local IMPLEMENT = [==[
PHASE 3 IMPLEMENT (isolated worktree; zig-lang and codemode-style skills are loaded).
- Implement ALL Bucket 1 runtime/API fixes before any Bucket 2 prompt/snippet edit. When several models stumbled on the same pattern, change the runtime, not the prompt. Accept a natural form that has one meaning; keep the refusal when the call is ambiguous.
- Prompt edits in server/src/prompts/codemode.zon, server/src/prompts/system.zon, and .ymir/prompts/*.zon (kept in sync); update tests/goldens in codemode/description.zig and prompts/texts.zig and sync .agents/skills/codemode-style/SKILL.md. Never drop tool contracts, return shapes, #ref:<name>:<hash> anchors, or proven guards. Mirror every legacy-alias change in ALL switches (lazy_collection.zig). Register helpers in BOTH codemode and workflow VMs.
- Language-specific behavior lives in .zon config, never per-language Zig branches. Closed sets are enums.
- Add focused regression tests that protect each fix (std.testing.allocator: 0 leaks); "No new tests needed" only if nothing silent can break.
- Run zig build check, narrow -Dfilter tests, contract_parity_test, diff_lint -Dbase=<base>, zig fmt, verify_table. Debug builds only.
- If CONTRACT names an existing ref, continue from it instead of starting fresh.
- On rework, fix EVERY item of the feedback below.
Call done{} with the branch name, a change list per bucket, and checks run.]==]

local RED = [==[
PHASE 3 RED TEAM (adversarial; read-only). Attack the full diff against base: canonical-ORM switch parity after alias changes, static_check and help.zig ARGUMENTS parity, setup_env registration in the workflow VM, strict __index optional-field vs typo behavior, auto-unwrap and count/pick disambiguation, allocator leaks and missing defer/errdefer, local-path or secret leaks, stray debug code, deprecated syntax (git.<verb>, db{}) left in prompts/topics/hints, lost closed-world contracts, per-language branches in .zig. Cite file:line and give a reproducing script for each blocker.
]==] .. VERDICT_PASS

local EVAL = [==[
PHASE 4a EVAL GATE. Work on the candidate (this run's worktree, or for verify_only check out the CONTRACT existing ref or current HEAD in your own worktree). Prefix every command result you rely on with the exact command.
1. Verification ladder (Debug): zig build check (all targets), zig fmt --check on changed .zig, narrow tests from verify_table, contract_parity_test, diff_lint -Dbase=<base> (0 fail, including local_path_leak), grep for 0 deprecated syntax hits outside rejection tests. Do not run full suite here.
2. ReleaseFast ORM bench (only here ReleaseFast is allowed): zig build bench; compare against base; do not build during a run that measures wall time.
3. Live codemode_eval for EACH suite in CONTRACT eval_suites with --model <eval_suite_model> --thinking medium, one run per suite, base vs candidate, interleaved complete pairs only; report each model alone and the decision rule BEFORE results.
4. P1205 failed-script audit: group every failed script by message, compare with the prompt text; if the text permitted the call it is a runtime defect (FAIL); keep the failed scripts and re-run them after fixes. Tools not installed in the test repo are not script errors.
Any regression, leak or runtime-defect failure means FAIL.]==] .. "\n" .. VERDICT_PASS

local NATURAL = [==[
PHASE 4b NATURAL REAL TASKS. Design exactly 3 short, realistic human-style tasks (small feature, small refactor, small bugfix/investigation) phrased as a person asks in chat: concept and goal only, no tool or helper names. Run each with model <eval_model from CONTRACT> as a separate subagent in a throwaway worktree on the candidate. Then audit the ENTIRE transcript of every run (not only done{}): what was written too much (verbose loops, redundant reads, boilerplate), too little (missing discovery, partial reads, skipped verification), which runtime errors, truncations or retries occurred and what the model itself noticed. Apply the P1205 rule: group script errors by message; a call the text permits is a runtime defect. Discard the throwaway worktrees (subagent.cleanup with discard=true). FAIL on any runtime-side defect or on a flaw that needs a fix.]==] .. "\n" .. VERDICT_PASS

local BENCH = [==[
PHASE 4c REPLAY AND PEER BENCH (Debug arm for replay; model <eval_model>). Follow only the parts that CONTRACT enables: replay_repeats=0 means skip replay, peer_repeats=0 means skip peer bench. Interleave base and candidate arms, compare complete pairs only, report each model alone, state the decision rule before results, count script errors with correct answers, model time (provider_ms, no retry waits), output tokens and turns, report also without tasks near the prompt examples, and say that one run per task is not proof of a small difference. Main target: fewer peer calls and lower model time. Do not build during a wall-time run. FAIL on any correctness or script-error regression.]==] .. "\n" .. VERDICT_PASS

local FINAL = [==[
PHASE 5 FINAL REVIEW (independent sign-off; read-only). Identify the candidate branch from the CONTRACT existing ref, or the BRANCH line of the previous stage summary below. Review the full diff against base for correctness, contract parity, leaks, local paths, and that every earlier gate finding is resolved. Confirm the closed loop completed: acceptance criteria 100%, natural tasks audited, eval gate passed. List residual risks and what was not checked.]==] .. "\n" .. VERDICT_PASS

local cb = {}

cb.init = function(ctx, args)
  if type(args.task) ~= "string" or trim(args.task) == "" then
    return fail("task must be a non-empty string")
  end
  local mode = pick(args.mode, "full")
  if type(mode) ~= "string" or not MODES[mode] then
    return fail("mode must be one of: full, probe_only, verify_only")
  end
  local base = pick(args.base, "main")
  if not ref_ok(base) then return fail("base must be a plain git ref (letters, digits, _ . / -; no '..')") end
  local existing = pick(args.existing, "")
  if existing ~= "" and not ref_ok(existing) then
    return fail("existing must be empty or a plain git ref/run id (letters, digits, _ . / -; no '..')")
  end
  if mode == "verify_only" and existing == "" then
    return fail("verify_only mode requires existing='yw_...' run id")
  end
  if existing ~= "" and string.find(existing, "^yw_%x+$") then
    ctx.runs.implement = existing
  end
  local rounds = int_in(pick(args.probe_rounds, "3"), 1, 10)
  if not rounds then return fail("probe_rounds must be an integer 1..10") end
  local replay = int_in(pick(args.replay_repeats, "1"), 0, 3)
  if not replay then return fail("replay_repeats must be an integer 0..3") end
  local peer = int_in(pick(args.peer_repeats, "1"), 0, 3)
  if not peer then return fail("peer_repeats must be an integer 0..3") end
  local suites, serr = parse_suites(pick(args.eval_suites, "ymir,natural,edit"))
  if not suites then return fail(serr) end
  local suite_model, e1 = model_ok(pick(args.eval_suite_model, "claude-subscription/claude-sonnet-5-5"))
  if not suite_model then return fail("eval_suite_model: " .. e1) end
  local eval_model, e2 = model_ok(pick(args.eval_model, "claude-subscription/claude-opus-5-5"))
  if not eval_model then return fail("eval_model: " .. e2) end
  local accept, aerr = parse_accept(args.accept)
  if not accept then return fail(aerr) end

  ctx.goal = args.task
  ctx.mode = mode
  ctx.base = base
  ctx.existing = existing
  ctx.rounds = rounds
  ctx.replay_repeats = replay
  ctx.peer_repeats = peer
  ctx.suites = suites
  ctx.eval_suite_model = suite_model
  ctx.eval_model = eval_model
  ctx.accept_text = table.concat(accept, "; ")
  ctx.skip_bench = (replay == 0 and peer == 0)
  ctx.round = 0
  ctx.rework = 0
  ctx.header = table.concat({
    "mode=" .. mode,
    "base=" .. base,
    "existing=" .. (existing == "" and "none" or existing),
    "probe_rounds=" .. rounds,
    "eval_suites=" .. table.concat(suites, ","),
    "eval_suite_model=" .. suite_model,
    "eval_model=" .. eval_model,
    "replay_repeats=" .. replay,
    "peer_repeats=" .. peer,
    "max_rework=" .. MAX_REWORK,
  }, "; ")
  return { ok = true, output = ctx.header }
end

cb.route_init = function(ctx, result, ok)
  if not ok then return "block" end
  if ctx.mode == "verify_only" then return "eval_gate" end
  return "baseline_mine"
end

cb.baseline_task = function(ctx)
  return build(ctx, { BASELINE })
end

cb.q_task = function(ctx)
  local o = outs(ctx)
  return build(ctx, {
    "QUESTIONNAIRE (Q) round " .. (ctx.round + 1) .. " of " .. ctx.rounds .. ".",
    READONLY,
    "CANDIDATE UNDER REVIEW (latest synthesized candidate, else baseline v0):\n" .. (o.synth or o.baseline_mine or ""),
    "LATEST PROBE FINDINGS (empty on round 1):\n" .. (o.probe_score or ""),
    Q_QUESTIONS,
  })
end

cb.synth_task = function(ctx)
  local o = outs(ctx)
  return build(ctx, {
    "SYNTH for round " .. (ctx.round + 1) .. " of " .. ctx.rounds .. ".",
    SYNTH,
    "PREVIOUS CANDIDATE (else baseline v0):\n" .. (o.synth or o.baseline_mine or ""),
    "PREVIOUS PROBE FINDINGS (empty on round 1):\n" .. (o.probe_score or ""),
    "QUESTIONNAIRE ANSWERS:\n" .. (ctx.prev or ""),
  })
end

cb.probe_task = function(ctx)
  local o = outs(ctx)
  return build(ctx, {
    "PROBE (P) round " .. (ctx.round + 1) .. " of " .. ctx.rounds .. ".",
    READONLY,
    "CANDIDATE (reference + 5 tasks):\n" .. (o.synth or ""),
    PROBE,
  })
end

cb.score_task = function(ctx)
  local o = outs(ctx)
  return build(ctx, {
    "SCORING of probe round " .. (ctx.round + 1) .. " of " .. ctx.rounds .. ".",
    SCORE,
    "CANDIDATE (reference + 5 tasks):\n" .. (o.synth or ""),
    "MODEL OUTPUTS (all probe branches):\n" .. (ctx.prev or ""),
  })
end

cb.route_probe = function(ctx, result, ok)
  local v = last_verdict(ctx.prev)
  if not ok and v ~= "CLEAN" and v ~= "FINDINGS" then return "block" end
  ctx.round = ctx.round + 1
  if v == "CLEAN" or ctx.round >= ctx.rounds then
    if ctx.mode == "probe_only" then return "done" end
    return "implement"
  end
  return "questionnaire"
end

cb.implement_task = function(ctx)
  local o = outs(ctx)
  return build(ctx, {
    IMPLEMENT,
    "LOCKED FINDINGS (Bucket 1 first, then Bucket 2):\n" .. (o.probe_score or ""),
    "FINAL CANDIDATE:\n" .. (o.synth or ""),
    "REWORK FEEDBACK (empty on first pass):\n" .. (ctx.feedback or ""),
  })
end

cb.red_task = function(ctx)
  return build(ctx, { RED })
end

cb.eval_task = function(ctx)
  return build(ctx, { EVAL })
end

cb.natural_task = function(ctx)
  return build(ctx, { NATURAL })
end

cb.bench_task = function(ctx)
  return build(ctx, {
    BENCH,
    "ENABLED: replay=" .. (ctx.replay_repeats > 0 and "yes x" .. ctx.replay_repeats or "no")
      .. "; peer bench=" .. (ctx.peer_repeats > 0 and "yes x" .. ctx.peer_repeats or "no"),
  })
end

cb.final_task = function(ctx)
  return build(ctx, { FINAL, "PREVIOUS STAGE SUMMARY:\n" .. (ctx.prev or "") })
end

cb.passed = function(ctx, result, ok)
  return ok == true and last_verdict(ctx.prev) ~= "FAIL"
end

cb.bounce = function(ctx, ok, pass_stage, fail_stage)
  if ok then return pass_stage end
  if ctx.mode == "verify_only" then return "block" end
  ctx.rework = ctx.rework + 1
  if ctx.rework > MAX_REWORK then return "block" end
  return fail_stage
end

cb.route_natural = function(ctx, result, ok)
  if not ok then return cb.bounce(ctx, false, "final_review", "implement") end
  if ctx.skip_bench then return "final_review" end
  return "replay_peer_bench"
end

return cb
