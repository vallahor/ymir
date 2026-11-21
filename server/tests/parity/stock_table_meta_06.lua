local t = setmetatable({3, 1, 2}, {__index=function() return 0 end}) table.sort(t) print(t[1], t[2], t[3], table.remove(t), #t)
