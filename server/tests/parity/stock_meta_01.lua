local base = {x = 1}
local t = setmetatable({}, {__index = base})
print(t.x, t.y, rawget(t, "x"))
local p = setmetatable({}, {__index = function(t, k) return k .. "!" end, __newindex = function(t, k, v) rawset(t, k, v * 2) end})
p.a = 5
print(p.a, p.b, rawget(p, "b"))
local chain = setmetatable({}, {__index = setmetatable({}, {__index = {deep = "yes"}})})
print(chain.deep, setmetatable({}, {__index = "abc"}).len == string.len)
local store = setmetatable({}, {__newindex = function(t, k, v) rawset(t, k, "via " .. v) end})
local proxy = setmetatable({}, {__newindex = store})
proxy.k = "x"
print(rawget(proxy, "k"), store.k)
local loop = setmetatable({}, {})
getmetatable(loop).__index = loop
print(pcall(function() return loop.x end))
local q = setmetatable({}, {__index = function(t, i) if i <= 3 then return i * 10 end end})
for i, v in ipairs(q) do print(i, v) end
print(pcall(function() local n = setmetatable({}, {__newindex = 1}) n.x = 1 end))
