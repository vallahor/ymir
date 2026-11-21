local log = {}
local p = setmetatable({}, {__index = function(t, k) log[#log + 1] = "get " .. k return k .. "!" end, __newindex = function(t, k, v) log[#log + 1] = "set " .. k rawset(t, k, v) end})
print(p.a) p.b = 2 print(p.b) print(table.concat(log, ", "))
local base = {greet = function(self) return "hi " .. self.name end}
local obj = setmetatable({name = "x"}, {__index = base}) print(obj:greet())
local ro = setmetatable({}, {__newindex = function() error("read-only", 2) end}) print(pcall(function() ro.x = 1 end))
