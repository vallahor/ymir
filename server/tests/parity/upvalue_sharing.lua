local function pair() local v = 0 return function(n) v = n end, function() return v end end
local set, get = pair() set(9) print(get())
local t = {} for i = 1, 3 do local j = i t[i] = function() j = j + 10 return j end end print(t[1](), t[1](), t[2]())
local function rec(n) if n <= 1 then return 1 end return n * rec(n - 1) end print(rec(20), rec(21))
