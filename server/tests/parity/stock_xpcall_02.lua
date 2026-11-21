local function inner() error("deep") end
local function outer() inner() end
print(xpcall(outer, debug.traceback))
