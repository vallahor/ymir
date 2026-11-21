local print, setmetatable, G = print, setmetatable, _G
print(_ENV == _G, _G._G == _G)
_ENV = setmetatable({}, {__index = G})
z = 1
print(z, G.z, rawget(_ENV, "z"))
function h() return z end
print(h(), G.h)
_ENV = G
print(z, h)
