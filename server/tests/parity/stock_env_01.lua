local print = print
do local _ENV = {x = 5} print(x) y = 7 print(y) end
print(x, y)
local function f(_ENV) return a + b end
print(f({a = 1, b = 2}))
local function g(_ENV) c = 3 end
local e = {} g(e) print(e.c, c)
local function mk() local _ENV = {v = 9} return function() return v end end
print(mk()())
do local _ENV <const> = {print = print, w = "const"} print(w) end
