local V = {} V.__index = V
local function v(x, y) return setmetatable({x = x, y = y}, V) end
V.__add = function(a, b) return v(a.x + b.x, a.y + b.y) end
V.__eq = function(a, b) return a.x == b.x and a.y == b.y end
V.__lt = function(a, b) return a.x < b.x end
V.__le = function(a, b) return a.x <= b.x end
V.__tostring = function(a) return "(" .. a.x .. "," .. a.y .. ")" end
V.__len = function() return 2 end
V.__call = function(self, k) return self[k] end
V.__concat = function(a, b) return tostring(a) .. tostring(b) end
V.__unm = function(a) return v(-a.x, -a.y) end
local a, b = v(1, 2), v(3, 4)
print(tostring(a + b), a == v(1, 2), a < b, a <= b, a > b, #a, a("y"), a .. b, tostring(-a))
print(rawequal(a, v(1, 2)), getmetatable(a) == V)
