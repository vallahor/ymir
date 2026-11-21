local a = collectgarbage("count")
local t = {} for i = 1, 20000 do t[i] = {i} end
print(collectgarbage("count") > a)
