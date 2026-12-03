-- The chunks of the codemode evaluator bench (tools/codemode_bench.zig), kept as data: plain Lua 5.4
-- with print and json only, so both evaluators run them as they are. tools/codemode_parity.lua reads
-- them too. Each entry keeps the form of the entries below: a name of word bytes and a long-bracket code.
return {
  { name = "empty", code = [[print("ok")]] },
  { name = "arith", code = [[
local s = 0
for i = 1, 3000000 do s = s + i % 7 * 3 - (i // 5) end
print(s)]] },
  { name = "float", code = [[
local s = 0.0
for i = 1, 1000000 do s = s + math.sin(i) * math.sqrt(i) end
print(string.format("%.3f", s))]] },
  { name = "tables", code = [[
local t = {}
for i = 1, 200000 do t[i] = (i * 7919) % 100003 end
table.sort(t)
local m = {}
for i = 1, #t do m["k" .. (t[i] % 1000)] = (m["k" .. (t[i] % 1000)] or 0) + 1 end
local n = 0
for _ in pairs(m) do n = n + 1 end
print(t[1], t[#t], n)]] },
  { name = "strings", code = [[
local parts = {}
for i = 1, 100000 do parts[#parts + 1] = string.format("%05d:%s", i, string.rep("x", i % 7)) end
local s = table.concat(parts, ",")
local count = 0
for w in s:gmatch("%d+") do count = count + 1 end
local r, k = s:gsub("x+", "y")
print(#s, count, k, s:find("12345", 1, true))]] },
  { name = "closures", code = [[
local function counter()
  local c = 0
  return function(d) c = c + d return c end
end
local f, total = counter(), 0
for i = 1, 1000000 do total = f(i % 3) end
print(total)]] },
  { name = "fib", code = [[
local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end
print(fib(27))]] },
  { name = "json", code = [[
local items = {}
for i = 1, 2000 do items[i] = { id = i, name = "item" .. i, tags = { "a", "b" }, ok = i % 2 == 0 } end
local n = 0
for _ = 1, 20 do
  local back = json.decode(json.encode({ items = items }))
  n = n + #back.items
end
print(n)]] },
}
