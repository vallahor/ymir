local function f(...) return select("#", ...), ... end
print(f()) print(f(nil)) print(f(1, nil, 3)) print(f(nil, nil))
local function g(...) local a, b = ... return a, b end print(g(1)) print(g(1, 2, 3))
local function h(...) local t = {...} return #t end print(h(1, 2, 3))
print((f(1, 2, 3)))
local function sum(...) local s = 0 for i = 1, select("#", ...) do s = s + (select(i, ...)) end return s end print(sum(1, 2, 3, 4))
print(table.unpack({f(4, 5)}))
