local function inner() return debug.traceback("msg", 1) end
local function outer() return inner() end
print(outer())
print(debug.traceback("plain"))
print(type(debug.getinfo), pcall(debug.traceback, nil))
