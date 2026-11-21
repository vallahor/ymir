local function mk(name) return setmetatable({}, {__close = function(o, e) print("close", name, e) end}) end
print(pcall(function() local a <close> = mk("e1") local b <close> = mk("e2") error("boom") end))
print(pcall(function() local a <close> = mk("n1") local b <close> = setmetatable({}, {__close = function() error("in close") end}) return 1 end))
print(pcall(function() local a <close> = setmetatable({}, {__close = function(o, e) print("a got", e) error("second", 0) end}) local b <close> = setmetatable({}, {__close = function(o, e) print("b got", e) error("first", 0) end}) error("orig", 0) end))
print(pcall(function() local x <close> = 42 end))
print(pcall(function() local x <close> = {} end))
local mt = {__close = function() print("mt close") end}
print(pcall(function() local t = setmetatable({}, mt) local x <close> = t mt.__close = nil end))
