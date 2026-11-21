local cs = {}
for i = 1, 20 do cs[i] = coroutine.wrap(function() coroutine.yield(i) error("never") end) cs[i]() end
print("left suspended")
