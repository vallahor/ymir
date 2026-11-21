print(xpcall(function() error("a") end, function(m) error("again") end))
local n = 0
print(xpcall(function() error("a") end, function(m) n = n + 1 if n < 3 then error("e" .. n, 0) end return "got " .. m end))
