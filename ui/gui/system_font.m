// CoreText owns the font data. No bytes from the system font catalog go to stb.
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#include <math.h>

// Slots stay valid until the renderer closes. Slot zero means a bundled face.
enum { face_limit = 64, base_size = 14, bitmap_side_max = 512, lookup_count = 4096 };
typedef struct {
    CTFontRef face[face_limit + 1];
    unsigned count;
    uint32_t code[lookup_count], glyph[lookup_count];
    uint8_t scratch[bitmap_side_max * bitmap_side_max];
} Faces;

Faces *ym_fonts_open(void) {
    @autoreleasepool {
        Faces *set = calloc(1, sizeof(*set));
        if (!set) return NULL;
        NSFont *fonts[] = {
            [NSFont systemFontOfSize:base_size weight:NSFontWeightRegular],
            [NSFont systemFontOfSize:base_size weight:NSFontWeightSemibold],
            [NSFont monospacedSystemFontOfSize:base_size weight:NSFontWeightRegular],
        };
        for (unsigned i = 0; i < 3; ++i) {
            if (fonts[i]) set->face[i + 1] = (CTFontRef)CFRetain((CTFontRef)fonts[i]);
        }
        set->count = 3;
        return set;
    }
}

void ym_fonts_close(Faces *set) {
    for (unsigned i = 1; i <= set->count; ++i) if (set->face[i]) CFRelease(set->face[i]);
    free(set);
}

// The high bits identify the owning face. A glyph number alone is not an atlas key.
static uint32_t resolve_glyph(Faces *set, unsigned slot, uint32_t scalar) {
    CTFontRef base = set->face[slot];
    if (!base || scalar > 0x10ffff) return 0;
    UniChar chars[2] = {scalar, 0};
    CFIndex n = 1;
    if (scalar >= 0x10000) {
        chars[0] = 0xd800 + ((scalar - 0x10000) >> 10);
        chars[1] = 0xdc00 + ((scalar - 0x10000) & 1023);
        n = 2;
    }
    CGGlyph g[2] = {0};
    if (CTFontGetGlyphsForCharacters(base, chars, g, n) && g[0]) return slot << 16 | g[0];
    CFStringRef str = CFStringCreateWithCharacters(NULL, chars, n);
    if (!str) return 0;
    CTFontRef other = CTFontCreateForString(base, str, CFRangeMake(0, n));
    CFRelease(str);
    if (!other) return 0;
    // CoreText's LastResort glyph is a placeholder, not coverage of the character.
    CFStringRef name = CTFontCopyPostScriptName(other);
    bool missing = name && CFEqual(name, CFSTR("LastResort"));
    if (name) CFRelease(name);
    uint32_t result = 0;
    if (!missing && CTFontGetGlyphsForCharacters(other, chars, g, n) && g[0]) {
        unsigned i = 1;
        for (; i <= set->count; ++i) if (set->face[i] && CFEqual(set->face[i], other)) break;
        if (i <= face_limit) {
            if (i > set->count) set->face[++set->count] = CFRetain(other);
            result = i << 16 | g[0];
        }
    }
    CFRelease(other);
    return result;
}

// Cache misses too: measuring and then painting the same missing character does
// not keep allocating strings and searching the system cascade.
uint32_t ym_fonts_lookup(Faces *set, unsigned slot, uint32_t scalar) {
    uint32_t code = slot << 21 | scalar;
    unsigned i = (code * 2654435761u) >> 20;
    if (set->code[i] != code) {
        set->code[i] = code;
        set->glyph[i] = resolve_glyph(set, slot, scalar);
    }
    return set->glyph[i];
}

bool ym_fonts_metrics(Faces *set, unsigned slot, unsigned px, float *ascent, float *line) {
    CTFontRef f = set->face[slot];
    if (!f) return false;
    double scale = (double)px / CTFontGetSize(f);
    *ascent = CTFontGetAscent(f) * scale;
    *line = (CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)) * scale;
    return true;
}

float ym_fonts_advance(Faces *set, uint32_t key, unsigned px) {
    CTFontRef f = set->face[key >> 16];
    CGGlyph g = key;
    return CTFontGetAdvancesForGlyphs(f, kCTFontOrientationHorizontal, &g, NULL, 1)
        * px / CTFontGetSize(f);
}

// The temporary bitmap has tightly packed rows, unlike the atlas subrectangle.
// Return its top-left offset in the renderer's downward-growing coordinates.
const uint8_t *ym_fonts_draw(Faces *set, uint32_t key, unsigned px, unsigned limit,
                   int16_t box[4]) {
    uint8_t *scratch = set->scratch;
    if (limit > bitmap_side_max) return NULL;
    CTFontRef f = CTFontCreateCopyWithAttributes(set->face[key >> 16], px, NULL, NULL);
    if (!f) return NULL;
    CGGlyph g = key;
    CGRect r = CTFontGetBoundingRectsForGlyphs(f, kCTFontOrientationHorizontal, &g, NULL, 1);
    bool drawn = false;
    if (!CGRectIsEmpty(r)) {
        double x = floor(CGRectGetMinX(r)) - 1, y = floor(CGRectGetMinY(r)) - 1;
        double w = ceil(CGRectGetMaxX(r)) + 1 - x, h = ceil(CGRectGetMaxY(r)) + 1 - y;
        if (w > 0 && h > 0 && w <= limit && h <= limit && fabs(x) < 32767 && fabs(y+h) < 32767) {
            memset(scratch, 0, (size_t)w * (size_t)h);
            CGContextRef ctx = CGBitmapContextCreate(scratch, w, h, 8, w, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
            if (ctx) {
                CGContextSetShouldSmoothFonts(ctx, false);
                CGPoint pos = {-x, -y};
                CTFontDrawGlyphs(f, &g, &pos, 1, ctx);
                CGContextRelease(ctx);
                box[0] = x; box[1] = -(y+h); box[2] = w; box[3] = h;
                drawn = true;
            }
        }
    }
    CFRelease(f);
    return drawn ? scratch : NULL;
}
