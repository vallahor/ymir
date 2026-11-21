setmetatable(_G, {__index=function(_,k) return "dflt_"..k end}) print(undefined_name, type(print))
