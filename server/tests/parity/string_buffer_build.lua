local parts = {} for i = 1, 100 do parts[#parts + 1] = string.format("%03d", i) end
local s = table.concat(parts, ",") print(#s, s:sub(1, 23), s:sub(-11))
local acc = "" for i = 1, 50 do acc = acc .. i end print(#acc, acc:sub(1, 15))
