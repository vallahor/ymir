local c = subagent.start{
  task = args.task or "implement", kind = "code", query_skip = "example",
}
local w = wait{runs = {c.run}}
local r = subagent.start{
  task = "review " .. c.run, kind = "review", of = c.run, query_skip = "example",
}
local rw = wait{runs = {r.run}}
if rw.runs[1].result:find("changes", 1, true) then
  local f = subagent.start{task = "rework", kind = "fix", query_skip = "example"}
  return wait{runs = {f.run}}.runs[1].result
end
return w.runs[1].result
