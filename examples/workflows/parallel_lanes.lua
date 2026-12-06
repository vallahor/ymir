local a = subagent.start{
  task = args.a or "lane A", kind = "code", scout_skip = "example",
}
local b = subagent.start{
  task = args.b or "lane B", kind = "code", scout_skip = "example",
}
local w = wait{runs = {a.run, b.run}}
return w.runs[1].result .. "; " .. w.runs[2].result
