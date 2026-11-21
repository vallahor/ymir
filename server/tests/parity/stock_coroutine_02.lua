local function gen(n)
  return coroutine.wrap(function()
    for i = 1, n do coroutine.yield(i, i * i) end
  end)
end
for i, sq in gen(4) do print(i, sq) end
local function walk(t)
  for _, v in ipairs(t) do
    if type(v) == "table" then walk(v) else coroutine.yield(v) end
  end
end
local flat = {}
for v in coroutine.wrap(function() walk({1, {2, {3, 4}}, 5}) end) do flat[#flat + 1] = v end
print(table.concat(flat, ","))
local prod = coroutine.create(function() for _, w in ipairs({"a", "b", "c"}) do coroutine.yield(w) end return "done" end)
while true do
  local ok, v = coroutine.resume(prod)
  print(ok, v, coroutine.status(prod))
  if coroutine.status(prod) == "dead" then break end
end
