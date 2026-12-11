// Declarations of stb_image, stb_image_resize2, and stb_image_write for Zig translation:
// PNG and JPEG decoders only, and no stdio.
#ifndef YMIR_GUI_STB_PNG_H
#define YMIR_GUI_STB_PNG_H
#include <stddef.h>
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_WRITE_NO_STDIO
#include "stb_image.h"
#include "stb_image_resize2.h"
#include "stb_image_write.h"
#endif
