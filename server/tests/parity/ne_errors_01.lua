text(pcall(error, "x", 0)) text(pcall(error, {code = 1})) text(select(2, pcall(function() error("y") end)))
text(pcall(function() local t = nil; return t.x end))
