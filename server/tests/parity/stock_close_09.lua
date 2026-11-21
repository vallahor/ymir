local log = {}
local mt = {__close = function(_, e) log[#log + 1] = "closed " .. tostring(e) end}
print(load(function() local x <close> = setmetatable({}, mt) error("reader err") end))
log[#log + 1] = "after" print(table.concat(log, "; "))
