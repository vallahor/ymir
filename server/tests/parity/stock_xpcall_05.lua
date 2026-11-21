local mt = {__close = function(o, e) print("close", e) end}
print(xpcall(function() local x <close> = setmetatable({}, mt) error("E", 0) end, function(m) print("handler", m) return "H:" .. m end))
