local t = {name = "x", list = {3, 2, 1}, flag = false, n = -7, f = 0.25, s = "line\nnext"}
local d = json.decode(json.encode(t))
print(d.name, table.concat(d.list, ","), d.flag, d.n, d.f, d.s == t.s)
print(json.encode(json.decode('{"z":1,"a":2,"m":{"y":1,"b":2}}')))
print(json.encode(json.decode("[1,[2,[3,[4]]]]")))
