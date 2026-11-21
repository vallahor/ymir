for k, v in string.gmatch("a=1, b=2, c=3", "(%w+)=(%w+)") do print(k, v) end
local t = {} for w in ("one two  three"):gmatch("%S+") do t[#t+1] = w end print(#t, table.concat(t, "|"))
for a, b in ("xay xby"):gmatch("x(.)()") do print(a, b) end
