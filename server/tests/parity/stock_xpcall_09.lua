local co = coroutine.wrap(function() pcall(function() coroutine.yield() end) end)
co()
local function g() error("E", 0) end
local ok, tb = xpcall(function() g() end, debug.traceback)
print(ok, tb:find("in upvalue 'g'", 1, true) ~= nil)
print(xpcall(function() co() error("after", 0) end, function(m) return debug.traceback(m):find("in function <", 1, true) ~= nil end))
