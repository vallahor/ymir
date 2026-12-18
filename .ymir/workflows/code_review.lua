-- Code -> Review -> Bounded Rework -> Re-review workflow.
local task, max_rounds = args.task or "implement requested change", args.max_rounds or 2
local q = args.query
local qs = not q and (args.query_skip or "workflow blueprint") or nil
local rev_task = args.review_task or ("Review diff and checks for: " .. task)
local latest = subagent.code{ task = task, name = "implement", query = q, query_skip = qs }.run
local r = wait{ runs = { latest } }.runs[1]
if r.state ~= "done" or r.status == "blocked" then
  return json.encode({ ok = false, stage = "code", run = latest, result = r.result })
end
for round = 1, max_rounds do
  local rev = subagent.review{
    task = rev_task, of = latest, name = "review-" .. round, query = q, query_skip = qs,
  }
  local rv = wait{ runs = { rev.run } }.runs[1]
  if rv.verdict == "approve" or (rv.verdict == "" and rv.status == "pass") then
    return json.encode({ ok = true, rounds = round, code_run = latest, review_run = rev.run })
  end
  if round == max_rounds then
    return json.encode({ ok = false, stage = "review", rounds = round, review_run = rev.run })
  end
  local fix = "Rework " .. latest .. " for: " .. task .. "\n" .. rv.result
  latest = subagent.code{ task = fix, name = "rework-" .. round, query = q, query_skip = qs }.run
  local rr = wait{ runs = { latest } }.runs[1]
  if rr.state ~= "done" or rr.status == "blocked" then
    return json.encode({ ok = false, stage = "rework", rounds = round, run = latest })
  end
end
