print(xpcall(function() pcall(error, "inner") error("outer", 0) end, function(m) return "H:" .. m end))
local co = coroutine.wrap(function() error("in co", 0) end)
print(xpcall(co, function(m) return "H:" .. m end))
print(xpcall(function() local co = coroutine.create(function() error("x", 0) end) return coroutine.resume(co) end, function(m) return "H" end))
