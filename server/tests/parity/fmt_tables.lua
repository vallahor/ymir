print(fmt("%s", {1, 2}) ~= nil)
print(fmt("%d items: %s", 3, "abc"))
print(pcall(fmt, "%d", {}))
