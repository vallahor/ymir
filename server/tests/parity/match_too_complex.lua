local ok,e=pcall(string.match,string.rep('x',250),string.rep('x?',250)); return tostring(ok)..' '..tostring(e)
