do local a <close> = setmetatable({}, {__close = function(o, e) print("closed a", e) end}) print("in block") end
local function f() local c <close> = setmetatable({}, {__close = function() print("closed c") end}) return "ret" end print(f())
print(pcall(function() local x <close> = 1 end))
local k <const> = 5 print(k * 2)
