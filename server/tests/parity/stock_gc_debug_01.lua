print(collectgarbage("count") > 0, math.type(collectgarbage("count")), select("#", collectgarbage("count")))
print(collectgarbage(), collectgarbage("collect"), collectgarbage("step"), collectgarbage("isrunning"))
print(collectgarbage("incremental"), collectgarbage("generational"), collectgarbage("incremental"))
print(collectgarbage("stop"), collectgarbage("isrunning"), collectgarbage("restart"), collectgarbage("isrunning"))
print(pcall(function() local x = collectgarbage("bogus") end))
print(collectgarbage("setpause", 100), collectgarbage("setstepmul", 200))
print(debug.traceback("msg"))
print(type(debug.traceback({})))
print(debug.traceback(nil) == nil, debug.traceback())
function gf(x) return debug.traceback("in gf", 1) end
local function lf() return gf(1) .. "" end
print(lf())
print(debug.traceback("lvl2", 2))
local i = debug.getinfo(1)
print(i.source, i.short_src, i.what, i.currentline, i.linedefined, i.lastlinedefined, i.nups, i.nparams, i.isvararg, i.name, i.namewhat, i.istailcall, i.func ~= nil)
local function f(a, b, ...)
  local x = 1
  local info = debug.getinfo(1, "Slnu")
  print(info.what, info.currentline, info.linedefined, info.lastlinedefined, info.nparams, info.isvararg, info.nups, info.short_src)
  print(debug.getlocal(1, 1), debug.getlocal(1, 2), debug.getlocal(1, -1))
  return info
end
f(10, 20, 30)
local g = debug.getinfo(f)
print(g.what, g.linedefined, g.lastlinedefined, g.currentline, g.nparams, g.isvararg, g.func == f, g.name)
local c = debug.getinfo(print)
print(c.what, c.source, c.short_src, c.currentline, c.linedefined, c.nparams, c.isvararg, c.nups)
print(debug.getinfo(100))
print(pcall(function() local x = debug.getinfo(1, ">") end))
print(pcall(function() local x = debug.getinfo(1, "q") end))
print(debug.getlocal(f, 1), debug.getlocal(f, 2), debug.getlocal(f, 3))
print(debug.gethook())
debug.sethook()
print(debug.gethook())
print(debug.getinfo(1, "S").what, debug.getinfo(1, "f").func ~= nil, debug.getinfo(1, "t").istailcall)
local function tc() return debug.getinfo(1, "t").istailcall end
print(tc())

