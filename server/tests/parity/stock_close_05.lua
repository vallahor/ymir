local function mk(name) return setmetatable({}, {__close = function(o, e) print("close", name, e) end}) end
local top <close> = mk("top")
print("end of chunk")
