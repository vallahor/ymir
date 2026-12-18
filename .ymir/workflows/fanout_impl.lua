-- Parallel fan-out implementation + fan-in review workflow.
local slices = args.slices or {}
if #slices == 0 then return json.encode({ ok = false, error = "args.slices is required" }) end
local ids = {}
for i, slice in ipairs(slices) do
  local tbl = type(slice) == "table"
  local task = tbl and slice.task or ("" .. slice)
  local name = (tbl and slice.name) or ("slice-" .. i)
  local sq = (tbl and slice.query) or args.query
  local skip = (tbl and slice.query_skip) or args.query_skip or "workflow blueprint"
  ids[#ids + 1] = subagent.code{
    task = task, name = name, query = sq, query_skip = not sq and skip or nil,
  }.run
end
local done = wait{ runs = ids }.runs
local failed = {}
for _, r in ipairs(done) do
  if r.state ~= "done" or r.status == "blocked" then
    failed[#failed + 1] = r.id
  end
end
if #failed > 0 then
  return json.encode({ ok = false, stage = "fanout", slices = ids, failed = failed })
end
local summary = "Review parallel slices: " .. table.concat(ids, ", ")
local rev_task = args.review_task and (args.review_task .. "\n" .. summary) or summary
local q = args.query
local qs = not q and (args.query_skip or "workflow blueprint") or nil
local rev = subagent.review{
  task = rev_task, of = ids[1], name = "fanin-review", query = q, query_skip = qs,
}
local rv = wait{ runs = { rev.run } }.runs[1]
local ok = rv.verdict == "approve" or (rv.verdict == "" and rv.status == "pass")
return json.encode({ ok = ok, slices = ids, review_run = rev.run, verdict = rv.verdict })
