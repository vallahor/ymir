local t = {} for i = 1, 1000 do t[i] = (i * 7919) % 1000 end table.sort(t) print(t[1], t[500], t[1000])
print(pcall(table.sort, t, function(a, b) return true end))
