local function r(n) return r(n + 1) + 1 end
local ok, e = pcall(r, 1) print(ok, e:match("stack overflow") ~= nil)
local function tail(n) if n == 0 then return "tail ok" end return tail(n - 1) end
print(tail(100))
local ok2, e2 = pcall(tail, 100000) print(ok2, tostring(e2):match("stack overflow") ~= nil)
local function deep(n) if n == 0 then return 0 end return 1 + deep(n - 1) end print(deep(150))
