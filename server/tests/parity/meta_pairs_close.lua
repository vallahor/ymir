local t = setmetatable({}, {__pairs = function(t) local i = 0 return function() i = i + 1 if i <= 3 then return i, i * i end end, t, nil end})
for k, v in pairs(t) do io.write(k, "=", v, " ") end io.write("\n")
local w = setmetatable({}, {__mode = "k"}) print(getmetatable(w).__mode)
local idx = setmetatable({}, {__index = {a = 1}}) print(idx.a, rawget(idx, "a"))
