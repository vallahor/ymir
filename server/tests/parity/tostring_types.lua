print(type(nil), type(1), type("s"), type({}), type(print), type(coroutine.create(function() end)), type(true))
print(tostring(nil), tostring(false), tostring(123), tostring("s"))
print(tostring({}):match("^table: ") ~= nil)
print(pcall(type))
