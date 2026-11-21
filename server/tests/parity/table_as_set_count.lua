local words = "the quick brown fox jumps over the lazy dog the end"
local cnt = {} for w in words:gmatch("%a+") do cnt[w] = (cnt[w] or 0) + 1 end
local keys = {} for k in pairs(cnt) do keys[#keys + 1] = k end table.sort(keys, function(a, b) if cnt[a] ~= cnt[b] then return cnt[a] > cnt[b] end return a < b end)
for i = 1, 4 do io.write(keys[i], "=", cnt[keys[i]], " ") end io.write("\n")
