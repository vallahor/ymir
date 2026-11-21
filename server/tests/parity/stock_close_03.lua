local function mk(name) return setmetatable({}, {__close = function(o, e) print("close", name, e) end}) end
local function iter() local i = 0 return function() i = i + 1 if i <= 3 then return i end end, nil, nil, mk("for") end
for i in iter() do if i == 2 then break end print("i", i) end
for i in iter() do end
print(pcall(function() for i in iter() do error("in for", 0) end end))
print(pcall(function() for i in next, {}, nil, 5 do end end))
local function h() for i in iter() do return "from for" end end
print(h())
