local t = setmetatable({}, {__pairs = function(t) return function(_, k) if not k then return 1, "one" end end, t, nil end})
for k, v in pairs(t) do print(k, v) end
local c = setmetatable({}, {__call = function(self, a, b) if type(a) == "table" then return "chained " .. b end return a + b end})
print(c(1, 2), pcall(c, 3, 4))
local it = setmetatable({}, {__call = function(self, s, k) k = (k or 0) + 1 if k <= 3 then return k end end})
for i in it do print(i) end
local cc = setmetatable({}, {__call = c})
print(cc(5))
print(pcall(function() local n = setmetatable({}, {}) n() end))
local o = setmetatable({}, {__index = {greet = function(self, w) return "hi " .. w end}})
print(o:greet("you"))
local gc = setmetatable({}, {__gc = function() end, __mode = "k"})
gc[{}] = 1
print(next(gc) ~= nil)
