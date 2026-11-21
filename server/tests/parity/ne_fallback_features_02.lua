local s = string.pack("<i4 z s1", 7, "ab", "xyz") text(#s, string.unpack("<i4 z s1", s)) text(string.packsize("i4i8"), string.packsize("!i4i8"))
