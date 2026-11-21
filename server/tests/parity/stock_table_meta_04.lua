local p = setmetatable({}, {__len=function() return 2.5 end}) print(pcall(table.insert, p, 1))
