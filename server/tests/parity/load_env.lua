local env = {print = print, x = 5}
local f = load("x = x + 1 return x", "chunk", "t", env) print(f(), env.x, x)
print(load("return ...")(1, 2))
local parts = {"return ", "1 ", "+ 2"} local i = 0
print(load(function() i = i + 1 return parts[i] end)())
print(pcall(load("error('in chunk')", "=named")))
print(load("syntax error", "=custom"))
