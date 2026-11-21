local t = table.move({1, 2, 3}, 1, 3, 2) print(table.concat(t, ","))
local d = table.move({1, 2, 3}, 1, 3, 1, {}) print(table.concat(d, ","))
local e = table.move({1, 2, 3, 4, 5}, 2, 4, 1) print(table.concat(e, ","))
