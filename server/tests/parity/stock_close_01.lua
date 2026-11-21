local function mk(name) return setmetatable({}, {__close = function(o, e) print("close", name, e) end}) end
do
  local a <close> = mk("a")
  local b <close> = mk("b")
  local c <close> = nil
  local d <close> = false
  print("body")
end
print("after")
for i = 1, 3 do local x <close> = mk("loop" .. i) if i == 2 then break end end
local function f() local y <close> = mk("f") return "ret", 1 end
print(f())
while true do local z <close> = mk("while") do local w <close> = mk("inner") break end end
local function g() local v <close> = mk("g") return (function() return "tail" end)() end
print(g())
local n = 0
repeat local r <close> = mk("rep" .. n) n = n + 1 until n == 2
