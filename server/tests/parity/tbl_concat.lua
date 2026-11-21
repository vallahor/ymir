print(table.concat({}), table.concat({1, 2, 3}), table.concat({"a", "b"}, ", "))
print(table.concat({1, 2, 3, 4}, "-", 2, 3), table.concat({1, 2}, "-", 3))
print(pcall(table.concat, {1, {}, 3}))
print(table.concat({1.5, 2, "x"}, " "))
