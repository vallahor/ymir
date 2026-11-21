local a, b = 1, 2 a, b = b, a print(a, b)
local function mr() return 1, 2, 3 end
local t = {mr(), mr()} print(#t)
local u = {mr(), (mr())} print(#u)
local x, y, z, w = mr() print(x, y, z, w)
print(mr(), "end") print("start", mr())
