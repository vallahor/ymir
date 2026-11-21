print("a" < "b", "abc" < "abd", "Z" < "a", "" < "a", "a" < "aa")
print("10" == 10, "10" + 0 == 10, 10 .. "" == "10")
print(pcall(function() return "a" < 1 end))
print(math.type("10" + 1), math.type("10.0" + 1), "0x10" + 0, " 5 " * 2)
