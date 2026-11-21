for i = 1, 300 do for v in coroutine.wrap(function() for j = 1, 10 do coroutine.yield(j) end end) do if v == 2 then break end end end
print("done")
