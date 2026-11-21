for i = 1, 3 do for j = 1, 3 do if j == 2 then goto continue end io.write(i, j, " ") ::continue:: end end io.write("\n")
local i = 1 ::top:: if i <= 3 then io.write(i, " ") i = i + 1 goto top end io.write("\n")
do goto skip print("never") ::skip:: end print("after")
local fns = {} for k = 1, 3 do local x = k * 10 fns[k] = function() return x end end print(fns[1](), fns[3]())
