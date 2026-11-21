local co = coroutine.wrap(function()
  local t = {3, 1, 2}
  local ok, e = pcall(table.sort, t, function(a, b) coroutine.yield("in sort") return a < b end)
  return "done " .. tostring(ok)
end)
local r = co() print(r)
local ok, e = pcall(co) print(ok, type(e))
