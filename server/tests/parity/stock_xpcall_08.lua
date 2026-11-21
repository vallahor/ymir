local gen = coroutine.wrap(function() xpcall(function() coroutine.yield(1) end, function(m) return m end) end)
print(xpcall(function() gen() error("first", 0) end, function(m) print("A handler for", m) return m end))
local function f() error("uncaught later", 0) end
print(pcall(f))
print(xpcall(function() error("second", 0) end, function(m) return "B:" .. m end))
