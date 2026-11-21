local function split(s, sep) local out = {} for p in (s .. sep):gmatch("(.-)" .. sep:gsub("%p", "%%%0")) do out[#out + 1] = p end return out end
local r = split("a,b,,c", ",") print(#r, table.concat(r, "|"))
local r2 = split("one::two::three", "::") print(#r2, r2[2])
print(("a b c"):gsub(" ", "_"))
print(("CamelCaseName"):gsub("(%u)", function(c) return "_" .. c:lower() end))
