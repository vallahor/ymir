local function s(...) local t = table.pack(...) for i = 1, t.n do t[i] = tostring(t[i]) end return table.concat(t, " ") end
print(1, 1.0, -0.0, 1e15, 1e16, 1e100, 2^53, 2^63, math.pi)
print(tostring(1/0), tostring(-1/0), tostring(0/0) == tostring(0/0))
print(s(100 // 1, 100 / 1, 3 % -2, -3 % 2, 3.5 % -2, 5 // 0.0, -5 // 0.0))
print(tonumber("0x1p4"), tonumber("1e2"), tonumber("  12  "), tonumber("12a"), tonumber(""), tonumber("z", 36), tonumber("777", 8), tonumber("11", 2))
print(pcall(tonumber))
