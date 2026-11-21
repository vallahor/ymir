local function f() return f() + 1 end
print(xpcall(f, function(m) return "H:" .. m end))
local seen = {} for k in pairs(_G) do seen[k] = true end print(seen.xpcall)
