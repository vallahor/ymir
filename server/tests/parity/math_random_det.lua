math.randomseed(42) local a = {} for i = 1, 5 do a[i] = math.random(1, 100) end
math.randomseed(42) local b = {} for i = 1, 5 do b[i] = math.random(1, 100) end
local same = true for i = 1, 5 do if a[i] ~= b[i] then same = false end end print(same)
local ok = true for i = 1, 200 do local r = math.random(3, 7) if r < 3 or r > 7 then ok = false end end print(ok)
local f = math.random() print(f >= 0 and f < 1, math.type(math.random(10)))
print(pcall(math.random, 5, 1))
