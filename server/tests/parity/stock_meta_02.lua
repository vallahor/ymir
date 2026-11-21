local V = {}
V.__index = V
V.__add = function(a, b) return setmetatable({x = a.x + b.x}, V) end
V.__sub = function(a, b) return "sub" end
V.__mul = function(a, b) return type(a) .. "*" .. type(b) end
V.__div = function() return "div" end
V.__mod = function() return "mod" end
V.__pow = function() return "pow" end
V.__unm = function(a, b) return "unm" .. tostring(rawequal(a, b)) end
V.__idiv = function() return "idiv" end
V.__band = function() return "band" end
V.__bor = function() return "bor" end
V.__bxor = function() return "bxor" end
V.__shl = function() return "shl" end
V.__shr = function() return "shr" end
V.__bnot = function() return "bnot" end
V.__concat = function(a, b) return "cat:" .. type(a) .. type(b) end
V.__len = function() return 42 end
V.__eq = function(a, b) return a.x == b.x end
V.__lt = function(a, b) return a.x < b.x end
V.__le = function(a, b) return a.x <= b.x end
V.__call = function(self, y) return self.x + y end
V.__tostring = function(v) return "V(" .. v.x .. ")" end
local function new(x) return setmetatable({x = x}, V) end
local a, b = new(1), new(2)
print((a + b).x, a - b, 2 * a, a * "s", a / 1, a % 1, a ^ 1, -a, a // 1)
print(a & 1, 1 | a, a ~ a, a << 1, a >> 1, ~a, 1.5 & a)
print(a .. "s", "s" .. a, 1 .. a, #a)
print(a == new(1), a ~= new(1), a == b, a < b, a <= b, a > b, a >= b, a == 1)
print(a(10), tostring(a), string.format("%s|%5s", b, a), a)
print(pcall(function() return a < 1 end))
print(pcall(function() return {} < {} end))
print(pcall(function() return {} .. "x" end))
