# stb image headers

Source: the stb copy of the Odin language repository, `vendor/stb/src`, at commit
`554d333be60abff5a4b9a8558274126022715690` (from `nothings/stb`).

- `stb_image.h`: v2.32
- `stb_image_resize2.h`: v2.50
- `stb_image_write.h`: v1.18

The reference server links these versions to scale a PNG down before a model gets it. The
server uses the same versions so that the same bytes give the same scaled PNG and the same
choice to keep the original. `server/src/agent/stb_png.c` builds them once, with the PNG
decoder only and no stdio. The headers are byte copies; `LICENSE` is the licence text at the
end of each header (MIT or public domain), the same in all three.

SHA-256 is listed before each path.

- `deb4f18c9ca21b751a1323019031c94c0bf5ca1d2929ef5913cc56f00aab6e91`
  `stb_image.h`
- `b04df6aa2fdd476ebcddcafd8e634014e34d29f89f6b648b137f2efa66f3bd47`
  `stb_image_resize2.h`
- `a8e7f77f0ccfdc9bac09a71268b131931ff81aafca82c393aeb6aaba10d9e7ca`
  `stb_image_write.h`
- `9407f57d550d1d36974de15c7aad3dbf21e59c4b3312fc762157f05fdea6ff41`
  `LICENSE`
