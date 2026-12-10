local c = subagent.start{
  task = args.task or "implement change", kind = "code", query_skip = "example",
}
local w = wait{runs = {c.run}}
return w.runs[1].result
