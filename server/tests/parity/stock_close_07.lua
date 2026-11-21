local mt = {__close = function(o, e) print("close", o.n) end}
do
local i = 0
::again::
local x <close> = setmetatable({n = i}, mt)
i = i + 1
if i < 3 then goto again end
print("end")
end
print("after")
