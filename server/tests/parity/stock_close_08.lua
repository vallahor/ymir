local log = {}
local mt = {__close = function(o, e) log[#log + 1] = o.n end}
local i = 0
::again::
local x <close> = setmetatable({n = i}, mt)
i = i + 1
if i < 3 then goto again end
print("end", table.concat(log, " "))
