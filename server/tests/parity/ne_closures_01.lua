local fs = {} for i = 1, 3 do fs[i] = function() return i end end text(fs[1](), fs[3]())
local function counter() local c = 0 return function() c = c + 1 return c end end
local a, b = counter(), counter() a() a() text(a(), b())
