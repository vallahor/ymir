-- Code -> Review -> Bounded Rework -> Re-review workflow.
local task = args.task or "implement requested change"
local max_rounds = args.max_rounds or 2
local review_task = args.review_task or ("Review diff and checks for: " .. task)
local latest = subagent.code{ task = task, name = "implement" }.run
local r = wait{ runs = { latest } }.runs[1]
if r.state ~= "done" or r.status == "blocked" then
  return { ok = false, stage = "code", run = latest, result = r.result }
end
for round = 1, max_rounds do
  local rev = subagent.review{ task = review_task, of = latest, name = "review-" .. round }
  local rv = wait{ runs = { rev.run } }.runs[1]
  if rv.verdict == "approve" or (rv.verdict == "" and rv.status == "pass") then
    return { ok = true, rounds = round, code_run = latest, review_run = rev.run }
  end
  if round == max_rounds then
    return { ok = false, stage = "review", rounds = round, review_run = rev.run }
  end
  local fix = "Address review feedback for: " .. task .. "\n" .. rv.result
  latest = subagent.code{ task = fix, of = latest, name = "rework-" .. round }.run
  local rr = wait{ runs = { latest } }.runs[1]
  if rr.state ~= "done" or rr.status == "blocked" then
    return { ok = false, stage = "rework", rounds = round, run = latest }
  end
end
