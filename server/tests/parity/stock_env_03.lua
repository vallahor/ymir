local G, pcall, print = _G, pcall, print
print(pcall(function() local _ENV = {} return x.y end))
print(pcall(function() local _ENV = nil return q end))
print(pcall(function() _ENV = nil return q end))
_ENV = G
print(pcall(function() local _ENV = 5 q = 1 end))
local log = {}
local env = setmetatable({}, {__index = function(t, k) log[#log + 1] = k return G[k] end, __newindex = function(t, k, v) rawset(t, k, v * 10) end})
local function f() local _ENV = env n = 4 return tostring(type(print)), n end
print(f())
print(table.concat(log, ","))
