local function counter() local n = 0 return function() n = n + 1 return n end end
local c1, c2 = counter(), counter() print(c1(), c1(), c2(), c1())
local fs = {} for i = 1, 3 do fs[i] = function() return i end end print(fs[1](), fs[2](), fs[3]())
local x = 1 local function g() x = x + 1 return x end g() print(x)
local function mk() local a = 0 return function() a = a + 1 return a end, function() return a end end
local inc, get = mk() inc() inc() print(get())
