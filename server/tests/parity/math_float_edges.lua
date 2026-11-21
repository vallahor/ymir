local function s(...) local t = table.pack(...) for i = 1, t.n do t[i] = tostring(t[i]) end return table.concat(t, " ") end
print(s(0.1 + 0.2 == 0.3, 0.1 + 0.2, 1e308 * 10, -1e308 * 10))
print(s(1 == 1.0, math.type(2^53), 2^53 + 1 == 2^53, 1e15 + 0.5))
print(s(3 / 2, 4 / 2, 7 // 2.0, -7 // 2.0, 7 % 2.5, -0.0 == 0.0, 1/(-0.0)))
print(s(string.format("%.17g", 0.1), string.format("%.0f", 0.5), string.format("%.0f", 1.5)))
print(s(math.floor(-0.0), math.ceil(-0.5), math.floor(2^62) == 2^62, math.type(math.floor(1e100))))
print(s(8 % 3.5, 2^-1, (-8)^(1/3) ~= (-8)^(1/3)))
