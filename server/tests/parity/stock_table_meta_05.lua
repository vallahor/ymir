local src = setmetatable({}, {__index=function(_, i) return i * 10 end}) local dst = table.move(src, 1, 3, 1, {}) print(dst[1], dst[2], dst[3])
