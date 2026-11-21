print(pcall(function() return type(load("goto done ::done::")) end))
local f = load("local i = 0 ::top:: i = i + 1 if i < 3 then goto top end return i") print(f())
