local t = {5, 2, 8, 1, 9, 3} table.sort(t) print(table.concat(t, " "))
table.sort(t, function(a, b) return a > b end) print(table.concat(t, " "))
local w = {"pear", "Apple", "fig", "banana"} table.sort(w) print(table.concat(w, " "))
table.sort(w, function(a, b) return #a < #b or (#a == #b and a < b) end) print(table.concat(w, " "))
local r = {{n="b", v=2}, {n="a", v=2}, {n="c", v=1}}
table.sort(r, function(x, y) if x.v ~= y.v then return x.v < y.v end return x.n < y.n end)
for _, e in ipairs(r) do io.write(e.n, e.v, " ") end io.write("\n")
print(pcall(table.sort, {1, "a", 2}))
