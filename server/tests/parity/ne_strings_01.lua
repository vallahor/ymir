text(("hello world"):gsub("o", "0"), ("k=v; a=b"):match("(%w+)=(%w+)"), ("abc"):rep(2, "-"), ("x"):byte())
for k, v in string.gmatch("a=1, b=2", "(%w+)=(%w+)") do text(k, v) end
