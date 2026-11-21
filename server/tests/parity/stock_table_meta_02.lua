local p = setmetatable({}, {__index=function(_, i) return "v" .. i end, __len=function() return 3 end})
print(table.concat(p, ","), table.unpack(p))
