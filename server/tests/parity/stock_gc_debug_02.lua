local obj = {}
function obj:m() return debug.traceback("m", 1) end
local t = {f = function() return obj:m() .. "" end}
local function up() return t.f() .. "" end
local function outer() return up() .. "" end
print(outer())
local function rec(n) if n == 0 then return debug.traceback() end return rec(n - 1) .. "" end
print(rec(30))
local h = load("return debug.traceback('ld')", "=chunk")
print(h())
local co = coroutine.create(function() print(debug.traceback("in co")) coroutine.yield() end)
coroutine.resume(co)
local function named() local i = debug.getinfo(1, "n") return i.name, i.namewhat end
print(named())
print(obj.n2 == nil, select("#", debug.sethook()))

