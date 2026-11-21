local log = {} local p = setmetatable({}, {__newindex=function(t, k, v) log[#log+1] = k .. "=" .. tostring(v) rawset(t, k, v) end})
table.insert(p, "a") table.insert(p, 1, "b") print(table.concat(log, " "), p[1], p[2])
