local parts = {"return ", "4", "2"}
local i = 0
print(load(function() i = i + 1 return parts[i] end)())
print(load(function() return {} end))
print(load(function() error("reader err") end))
print(load("return 1", "x", "b"))
print(pcall(load, 5))
local d = string.dump(function(a) return a * 2 end)
print(type(d), d:sub(1, 4) == "\27Lua")
print(load(d)(21))
print(load(d, "d", "t"))
print(pcall(string.dump, math.abs))
print(pcall(function() local x = string.dump() end))
local up = 10
local h = function() return up end
print(type(load(string.dump(h))()))
local k = function() return gx end
gx = "global"
print(load(string.dump(k))())
print(load(string.dump(k), "k", "b", {gx = "env"})())
print(load(string.dump(k, true))())
