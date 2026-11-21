local t = {} for i = 1, 10 do t[i] = i end print(#t)
t[11] = nil print(#t)
local s = {n = 1, 1, 2} print(#s, s.n)
print(#{1, 2, 3, nil}, #"", #{n = 3})
