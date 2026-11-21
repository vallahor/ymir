print(select("#", string.find("a", "b", 1, true)), select("#", string.find("a", "b")), select("#", ("a"):match("b")), select("#", string.find("abc", "", 5, true)))
print(tostring(string.find("a", "b", 1, true)), select("#", string.gsub("a", "b", "c")), select("#", ("a"):gmatch("b")()))
