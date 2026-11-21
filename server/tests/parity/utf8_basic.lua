local s = "héllo wörld €"
print(#s, utf8.len(s), utf8.char(72, 233, 8364, 128512))
for p, c in utf8.codes("aé€") do print(p, c) end
print(utf8.codepoint("héllo", 1, -1))
print(utf8.offset("aé€b", 3), utf8.offset("aé€b", -1), utf8.offset("aé€b", 0, 3))
print(utf8.len("\xff"), utf8.len("abc", 2), utf8.len("", 1))
print(utf8.charpattern, pcall(utf8.codepoint, "\xff"))
local n = 0 for ch in s:gmatch(utf8.charpattern) do n = n + 1 end print(n)
