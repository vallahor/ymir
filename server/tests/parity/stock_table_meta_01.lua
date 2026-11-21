local lt={__lt=function(a,b) return a.k<b.k end} local l={} for i=1,5 do l[i]=setmetatable({k=6-i},lt) end table.sort(l) local o={} for i=1,5 do o[i]=l[i].k end print(table.concat(o, " "))
