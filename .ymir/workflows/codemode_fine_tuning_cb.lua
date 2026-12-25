-- Deterministic callbacks for .ymir/workflows/codemode_fine_tuning.zon.
-- Zero LLM tokens: input validation, contract header, and stage routing.

local VALID_MODES = { full = true, probe_only = true, verify_only = true }
local VALID_SUITES = { ymir = true, natural = true, edit = true, oss = true, replay = true }

local function format_accept(accept)
  if type(accept) == "string" and accept ~= "" then
    return accept
  end
  if type(accept) == "table" and #accept > 0 then
    return table.concat(accept, "; ")
  end
  return nil
end

local function validate_suites(raw)
  local parts = {}
  local bad = {}
  for piece in string.gmatch(raw, "[^,]+") do
    local s = string.match(piece, "^%s*(.-)%s*$")
    if s ~= "" then
      parts[#parts + 1] = s
      if not VALID_SUITES[s] then bad[#bad + 1] = s end
    end
  end
  if #parts == 0 then
    return false, "eval_suites must list at least one suite (ymir,natural,edit,oss,replay)"
  end
  if #bad > 0 then
    return false, "unknown eval suite(s): " .. table.concat(bad, ", ")
  end
  return true, table.concat(parts, ",")
end

return {
  prepare = function(ctx, args)
    local mode = (args.mode and args.mode ~= "") and args.mode or "full"
    local base = (args.base and args.base ~= "") and args.base or "HEAD"
    local pr = tonumber(args.probe_rounds or "3")
    local rr = tonumber(args.replay_repeats or "1")
    local pp = tonumber(args.peer_repeats or "2")
    local suites_raw = (args.eval_suites and args.eval_suites ~= "") and args.eval_suites or "ymir,natural,edit,oss"
    local suite_model = (args.eval_suite_model and args.eval_suite_model ~= "")
      and args.eval_suite_model or "claude-subscription/claude-sonnet-5-5"
    local eval_model = (args.eval_model and args.eval_model ~= "")
      and args.eval_model or "claude-subscription/claude-opus-5-5"

    ctx.mode = mode
    ctx.base = base
    ctx.probe_rounds = pr or 3
    ctx.probe_round = 0
    ctx.eval_suites = suites_raw
    ctx.eval_suite_model = suite_model
    ctx.eval_model = eval_model
    ctx.replay_repeats = rr or 1
    ctx.peer_repeats = pp or 2

    local work = args.existing
    if type(work) == "string" and work:find("^yw_%x+$") then
      ctx.runs.implement = work
    end

    local hdr = "\n\n--- FINE-TUNING CONTRACT (NON-NEGOTIABLE) ---\n"
      .. "- mode=" .. mode .. " | base=" .. base
      .. " | probe_rounds=" .. ctx.probe_rounds
      .. " | eval_suites=" .. suites_raw
      .. " | eval_suite_model=" .. suite_model
      .. " | eval_model=" .. eval_model
      .. " | replay_repeats=" .. ctx.replay_repeats
      .. " | peer_repeats=" .. ctx.peer_repeats .. "\n"
      .. "- Priority: CORRECTNESS > SPEED > TOKENS (no arbitrary bloat cap).\n"
      .. "- Speed & smartness: teach the FULL power of codemode + lazy ORM + symbols{}\n"
      .. "  + parallel batching + `local q = ...` scan reuse for 1-turn execution (or fast\n"
      .. "  scout -> complete compute 2-turn when faster). Zero timid sampling loops.\n"
      .. "- Generalist ONLY: NEVER add recipes tailored to one benchmark question.\n"
      .. "- Preserve closed-world ->{...} contracts, method-only : helpers, try(expr),\n"
      .. "  tagged raw strings [=x[...]=x], and sync .agents/skills/codemode-style/SKILL.md.\n"
      .. "- Forbidden: Lua string-conversion global, gemini-4-carbon, local/personal paths.\n"
      .. "- P1205: read EVERY failed script first; fix Zig runtime/text mismatches before\n"
      .. "  editing prompt wording. Model benches run in Debug via /tmp/ymir-eval-arm.\n"
    if type(work) == "string" and work ~= "" then
      hdr = hdr .. "- existing=" .. work .. " (harden/verify; do not re-implement from scratch).\n"
    end
    local acc = format_accept(args.accept)
    if acc then
      hdr = hdr .. "- Extra acceptance criteria: " .. acc .. "\n"
    end
    return ctx.task .. hdr
  end,

  validate_init = function(ctx, args)
    if not VALID_MODES[ctx.mode] then
      return { ok = false, output = "invalid mode (expected full|probe_only|verify_only): " .. ctx.mode }
    end
    if ctx.mode == "verify_only" and not ctx.runs.implement then
      return { ok = false, output = "verify_only mode requires existing='yw_...' run id" }
    end
    local pr = tonumber(args.probe_rounds or "3")
    if not pr or pr < 1 or pr > 10 then
      return { ok = false, output = "invalid probe_rounds (expected 1..10)" }
    end
    local rr = tonumber(args.replay_repeats or "1")
    if not rr or rr < 0 or rr > 3 then
      return { ok = false, output = "invalid replay_repeats (expected 0..3)" }
    end
    local pp = tonumber(args.peer_repeats or "2")
    if not pp or pp < 0 or pp > 3 then
      return { ok = false, output = "invalid peer_repeats (expected 0..3)" }
    end
    local ok_suites, suites_msg = validate_suites(ctx.eval_suites)
    if not ok_suites then
      return { ok = false, output = suites_msg }
    end
    ctx.eval_suites = suites_msg
    if string.find(ctx.eval_model, "gemini-4-carbon", 1, true)
      or string.find(ctx.eval_suite_model, "gemini-4-carbon", 1, true)
    then
      return { ok = false, output = "gemini-4-carbon is forbidden (lesson 427)" }
    end
    return {
      ok = true,
      output = "validated mode=" .. ctx.mode .. " base=" .. ctx.base .. " suites=" .. ctx.eval_suites,
    }
  end,

  route_after_init = function(ctx, ok)
    if not ok then return "block" end
    return ctx.mode == "verify_only" and "eval_gate" or "baseline_mine"
  end,

  route_after_probe = function(ctx, args, ok)
    if not ok and (ctx.probe_round or 0) < (ctx.probe_rounds or 3) then
      return "questionnaire_fanout"
    end
    if not ok then return "block" end
    if ctx.mode == "probe_only" then return "done" end
    if type(args.existing) == "string" and args.existing ~= "" then
      return "red_team"
    end
    return "implement"
  end,

  route_after_check = function(ctx, result, ok)
    if ok or (type(result) == "table" and result.status == "skipped") then
      return "eval_gate"
    end
    return "implement"
  end,

  route_after_natural = function(ctx, ok)
    if not ok then return "implement" end
    if (ctx.replay_repeats or 0) == 0 and (ctx.peer_repeats or 0) == 0 then
      return "final_review"
    end
    return "replay_peer_bench"
  end,
}
