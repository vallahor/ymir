print(pcall(string.rep, "x", 1 << 40))
print(#string.rep("ab", 1000), #string.rep("a", 10, ","))
local ok = pcall(function() local s = "x" for i = 1, 40 do s = s .. s end end) print(ok)
