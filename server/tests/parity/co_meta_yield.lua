local mt = {__index = function(t, k) return coroutine.yield(k) end, __add = function(a, b) return coroutine.yield("add") end}
local co = coroutine.wrap(function() local t = setmetatable({}, mt) local v = t.foo local w = t + 1 return v, w end)
print(co()) print(co("vfoo")) print(co("vadd"))
local it = coroutine.wrap(function() for k, v in pairs({a = 1}) do coroutine.yield(k, v) end return "end" end)
print(it()) print(it())
