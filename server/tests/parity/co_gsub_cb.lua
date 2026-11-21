local co = coroutine.create(function()
  return string.gsub("abc", "%w", function(c) coroutine.yield(c) return c:upper() end)
end)
for i = 1, 5 do local r = table.pack(coroutine.resume(co)) print(i, r[1], r[2], coroutine.status(co)) if coroutine.status(co) == "dead" then break end end
