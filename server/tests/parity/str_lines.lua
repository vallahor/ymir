local n = 0 for l in string.lines("a\nb\n\nc") do n = n + 1 print(n, "[" .. l .. "]") end
for l in string.lines("") do print("never") end
for l in string.lines("x\r\ny\n") do print("[" .. l .. "]") end
