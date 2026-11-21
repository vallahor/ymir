local function f() error("e", 2) end local function g() return f() end local function h() f() end text(select(2, pcall(g)), select(2, pcall(h)))
