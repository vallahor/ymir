setmetatable(_G, {__newindex=function(t,k,v) rawset(t, k, v * 2) end, __index=function(_, k) error("undefined variable " .. k, 2) end})
x = 21 print(x) x = 5 print(x) print(pcall(function() return y end))
