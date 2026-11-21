local function range(n) return coroutine.wrap(function() for i = 1, n do coroutine.yield(i) end end) end
local s = 0 for i in range(10) do s = s + i end print(s)
local function perm(a, n) n = n or #a if n <= 1 then coroutine.yield(a) else for i = 1, n do a[n], a[i] = a[i], a[n] perm(a, n - 1) a[n], a[i] = a[i], a[n] end end end
local c = 0 for p in coroutine.wrap(function() perm({1, 2, 3, 4}) end) do c = c + 1 end print(c)
print(coroutine.isyieldable(), select("#", coroutine.running()))
local co = coroutine.create(function(...) local a, b = coroutine.yield(...) return a + b end)
print(coroutine.resume(co, 1, 2)) print(coroutine.resume(co, 3, 4)) print(coroutine.resume(co))
