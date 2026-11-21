local co = coroutine.create(function()
  local ok, err = pcall(function() coroutine.yield(1) error("after") end)
  coroutine.yield(ok, err)
  local ok2, v = xpcall(function() return coroutine.yield(2) end, debug.traceback)
  return ok2, v
end)
print(coroutine.resume(co)) print(coroutine.resume(co)) print(coroutine.resume(co)) print(coroutine.resume(co, "final"))
