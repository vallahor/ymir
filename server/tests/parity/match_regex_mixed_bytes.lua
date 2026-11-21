local ok,e=pcall(string.find,string.rep('a',200000),string.rep('a-',12)..'b'); return tostring(ok)..' '..tostring(e)
