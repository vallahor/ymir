for i = 10, 1, -3 do io.write(i, " ") end io.write("\n")
for i = 1, 0 do print("never") end
for i = 1.0, 2.0, 0.5 do io.write(i, " ") end io.write("\n")
local n = 0 while n < 5 do n = n + 1 if n == 3 then break end end print(n)
local r = 0 repeat local k = r r = r + 1 until k >= 3 print(r)
for i = math.maxinteger - 2, math.maxinteger do io.write(i, " ") end io.write("\n")
for i = math.mininteger, math.mininteger + 2 do io.write(i, " ") end io.write("\n")
print(pcall(function() for i = 1, 10, 0 do end end))
print(pcall(function() for i = "a", 2 do end end))
