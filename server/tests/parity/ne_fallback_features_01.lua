local i = 0 ::top:: i = i + 1 if i < 3 then goto top end for j = 1, 3 do if j == 2 then goto continue end text(j) ::continue:: end text(i)
