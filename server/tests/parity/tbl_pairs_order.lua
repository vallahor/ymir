local t = {10, 20, 30} for i, v in ipairs(t) do print(i, v) end
local keys = {} for k in pairs({x = 1, y = 2, z = 3, 1, 2}) do keys[#keys + 1] = tostring(k) end
table.sort(keys) print(table.concat(keys, " "))
local c = 0 for k, v in next, {a = 1, b = 2} do c = c + v end print(c)
print(next({}), type(next), rawlen({1, 2}), rawequal(t, t), rawget(t, 1))
