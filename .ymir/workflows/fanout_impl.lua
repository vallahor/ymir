-- Parallel fan-out implementation + fan-in review workflow.
local slices = args.slices or {}
if #slices == 0 then return { ok = false, error = "args.slices is required" } end
local ids = {}
for i, slice in ipairs(slices) do
  local task = type(slice) == "table" and slice.task or tostring(slice)
  local name = (type(slice) == "table" and slice.name) or ("slice-" .. i)
  ids[#ids + 1] = subagent.code{ task = task, name = name }.run
end
local done = wait{ runs = ids }.runs
local failed = {}
for _, r in ipairs(done) do
  if r.state ~= "done" or r.status == "blocked" then
    failed[#failed + 1] = r.id
  end
end
if #failed > 0 then
  return { ok = false, stage = "fanout", slices = ids, failed = failed }
end
local summary = "Review parallel slices: " .. table.concat(ids, ", ")
local rev_task = args.review_task and (args.review_task .. "\n" .. summary) or summary
local rev = subagent.review{ task = rev_task, of = ids[1], name = "fanin-review" }
local rv = wait{ runs = { rev.run } }.runs[1]
local ok = rv.verdict == "approve" or (rv.verdict == "" and rv.status == "pass")
return { ok = ok, slices = ids, review_run = rev.run, verdict = rv.verdict }
