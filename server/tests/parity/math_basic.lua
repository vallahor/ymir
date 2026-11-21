local function s(...) local t = table.pack(...) for i = 1, t.n do t[i] = tostring(t[i]) end return table.concat(t, " ") end
print(math.floor(3.7), math.ceil(3.2), math.floor(-3.5), math.ceil(-3.5), math.abs(-4), math.abs(-4.5))
print(math.max(1, 5, 3), math.min(1, 5, 3), math.max(1.5, 2), math.min(-1, -1.5))
print(math.sqrt(16), math.sqrt(2), 2^10, 10 // 3, 10 % 3, -10 // 3, -10 % 3)
print(math.fmod(7, 3), math.fmod(-7, 3), math.fmod(7, -3), math.modf(3.7), math.modf(-3.7))
print(s(math.huge, -math.huge), math.maxinteger, math.mininteger)
print(math.tointeger(3.0), math.tointeger(3.5), math.tointeger("8"), math.type(1), math.type(1.0), math.type("1"))
print(math.ult(1, -1), math.exp(0), math.log(1), math.log(8, 2), math.log(100, 10))
print(string.format("%.4f %.4f %.4f", math.sin(1), math.cos(1), math.atan(1, 2)))
