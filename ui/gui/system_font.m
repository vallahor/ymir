// CoreText owns the font data. No bytes from the system font catalog go to stb.
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#include <math.h>

// Slots stay valid until the renderer closes. Slot zero means a bundled face.
enum { face_limit = 64, base_size = 14, bitmap_side_max = 512, lookup_count = 4096 };
typedef struct {
    CTFontRef face[face_limit + 1];
    unsigned count;
    unsigned role[face_limit + 1];
    uint64_t kern_keys[lookup_count];
    float kern_values[lookup_count];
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

static uint32_t keep_glyph(Faces *set, CTFontRef font, CGGlyph glyph) {
    for (unsigned i = 1; i <= set->count; ++i) {
        if (set->face[i] && CFEqual(set->face[i], font)) return i << 16 | glyph;
    }
    if (set->count == face_limit) return 0;
    // LastResort shows placeholders, not coverage of the character.
    CFStringRef name = CTFontCopyPostScriptName(font);
    bool missing = name && CFEqual(name, CFSTR("LastResort"));
    if (name) CFRelease(name);
    if (missing) return 0;
    set->face[++set->count] = CFRetain(font);
    return set->count << 16 | glyph;
}

// Ask CoreText to shape the whole bounded grapheme. A supported joined emoji
// becomes one glyph, in the selected fallback font, with its own atlas key.
uint32_t ym_fonts_sequence(Faces *set, unsigned slot, const uint8_t *bytes, unsigned length) {
    if (!set->face[slot] || !length || length > 64) return 0;
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
        if (!text) return 0;
        NSAttributedString *attr = [[NSAttributedString alloc] initWithString:text
            attributes:@{NSFontAttributeName: (NSFont *)set->face[slot]}];
        CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)attr);
        [attr release];
        [text release];
        if (!line) return 0;
        CFArrayRef runs = CTLineGetGlyphRuns(line);
        uint32_t result = 0;
        if (CFArrayGetCount(runs) == 1 && CTLineGetGlyphCount(line) == 1) {
            CTRunRef run = CFArrayGetValueAtIndex(runs, 0);
            CGGlyph glyph = 0;
            CTRunGetGlyphs(run, CFRangeMake(0, 1), &glyph);
            CTFontRef font = CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
            if (font && glyph) result = keep_glyph(set, font, glyph);
        }
        CFRelease(line);
        return result;
    }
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
    uint32_t result = CTFontGetGlyphsForCharacters(other, chars, g, n) && g[0]
        ? keep_glyph(set, other, g[0]) : 0;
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

// Optical size is a property of the logical face, not of the display density.
unsigned ym_fonts_slot(Faces *set, unsigned base, float points) {
    if (base == 3 || points == base_size) return base;
    for (unsigned i = 1; i <= set->count; ++i) {
        if (!set->face[i] || CTFontGetSize(set->face[i]) != points) continue;
        if (set->role[i] == base) return i;
    }
    if (set->count == face_limit) return base;
    NSFont *font = [NSFont systemFontOfSize:points weight:base == 2 ? NSFontWeightSemibold : NSFontWeightRegular];
    if (!font) return base;
    set->face[++set->count] = CFRetain((CTFontRef)font);
    set->role[set->count] = base;
    return set->count;
}

// The first pen of a pair includes the face's optical spacing. Use the same pen in layout
// and paint. The cache holds em-relative values, so one entry works at every screen density.
float ym_fonts_pair(Faces *set, unsigned slot, unsigned px, uint32_t first, uint32_t second) {
    uint64_t key = ((uint64_t)slot << 42) | ((uint64_t)first << 21) | second;
    unsigned i = (unsigned)((key ^ (key >> 32)) * 2654435761u) >> 20;
    if (set->kern_keys[i] == key) return set->kern_values[i] * px;
    float value = 0;
    @autoreleasepool {
        CTFontRef font = set->face[slot];
        // Supplementary characters can form multi-scalar emoji. Their own shaping path sets
        // the advance and the atlas key of the complete sequence.
        if (first <= UINT16_MAX && second <= UINT16_MAX) {
            UniChar chars[] = {(UniChar)first, (UniChar)second};
            CGGlyph glyphs[2];
            if (CTFontGetGlyphsForCharacters(font, chars, glyphs, 2)) {
                NSString *s = [NSString stringWithCharacters:chars length:2];
                NSAttributedString *a = [[NSAttributedString alloc] initWithString:s
                    attributes:@{NSFontAttributeName:(NSFont *)font, NSLigatureAttributeName:@0}];
                CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)a);
                if (line) {
                    double pen = CTLineGetOffsetForStringIndex(line, 1, NULL);
                    double advance = CTFontGetAdvancesForGlyphs(font, 0, glyphs, NULL, 1);
                    if (pen > 0) value = (pen - advance) / CTFontGetSize(font);
                    CFRelease(line);
                }
                [a release];
            }
        }
    }
    set->kern_keys[i] = key;
    set->kern_values[i] = value;
    return value * px;
}

bool ym_fonts_metrics(Faces *set, unsigned slot, unsigned px, float *ascent, float *line,
                      float *cap, float *x_height) {
    CTFontRef f = set->face[slot];
    if (!f) return false;
    double scale = (double)px / CTFontGetSize(f);
    *ascent = CTFontGetAscent(f) * scale;
    *cap = CTFontGetCapHeight(f) * scale;
    *x_height = CTFontGetXHeight(f) * scale;
    *line = (CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)) * scale;
    return true;
}

float ym_fonts_advance(Faces *set, uint32_t key, unsigned px) {
    CTFontRef f = set->face[key >> 16];
    CGGlyph g = key;
    return CTFontGetAdvancesForGlyphs(f, kCTFontOrientationHorizontal, &g, NULL, 1)
        * px / CTFontGetSize(f);
}

// Rasterize the selected optical face, not a new face at the display pixel size.
// Each translated outline contributes independently; blending the four fills into
// one context would count partial coverage more than once.
static bool draw_outline(Faces *set, CTFontRef face, CGGlyph glyph, unsigned px,
                         unsigned limit, unsigned phase, int16_t box[4]) {
    if (CTFontGetSymbolicTraits(face) & kCTFontColorGlyphsTrait) return false;
    CGFloat scale = px / CTFontGetSize(face);
    CGAffineTransform transform = CGAffineTransformMakeScale(scale, scale);
    CGPathRef path = CTFontCreatePathForGlyph(face, glyph, &transform);
    if (!path) return false;
    CGRect bounds = CGPathGetPathBoundingBox(path);
    const CGFloat half_growth = 0.225, shift = phase * 0.25;
    CGFloat x = floor(CGRectGetMinX(bounds) + shift - half_growth) - 1;
    CGFloat y = floor(CGRectGetMinY(bounds) - half_growth) - 1;
    CGFloat w = ceil(CGRectGetMaxX(bounds) + shift + half_growth) + 1 - x;
    CGFloat h = ceil(CGRectGetMaxY(bounds) + half_growth) + 1 - y;
    CGContextRef ctx = NULL;
    if (!CGRectIsEmpty(bounds) && w > 0 && h > 0 && w <= limit && h <= limit &&
        fabs(x) < 32767 && fabs(y+h) < 32767) {
        ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, NULL, kCGImageAlphaOnly);
    }
    if (ctx) {
        uint8_t *sample = CGBitmapContextGetData(ctx);
        size_t stride = CGBitmapContextGetBytesPerRow(ctx), width = w, height = h;
        memset(set->scratch, 0, width * height);
        for (unsigned i = 0; i < 4; ++i) {
            CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
            CGContextSaveGState(ctx);
            CGContextTranslateCTM(ctx, shift - x + ((i & 1) ? half_growth : -half_growth),
                                  -y + ((i & 2) ? half_growth : -half_growth));
            CGContextAddPath(ctx, path);
            CGContextFillPath(ctx);
            CGContextRestoreGState(ctx);
            for (size_t row = 0; row < height; ++row) {
                uint8_t *dst = set->scratch + row * width;
                for (size_t col = 0; col < width; ++col) {
                    uint8_t alpha = sample[row * stride + col];
                    if (alpha > dst[col]) dst[col] = alpha;
                }
            }
        }
        box[0] = x; box[1] = -(y+h); box[2] = w; box[3] = h;
        CGContextRelease(ctx);
    }
    CGPathRelease(path);
    return ctx != NULL;
}

// The temporary bitmap has tightly packed rows, unlike the atlas subrectangle.
// Return its top-left offset in the renderer's downward-growing coordinates.
const uint8_t *ym_fonts_draw(Faces *set, uint32_t key, unsigned px, unsigned limit,
                   unsigned phase, bool *outlined, int16_t box[4]) {
    uint8_t *scratch = set->scratch;
    if (limit > bitmap_side_max || phase >= 4) return NULL;
    *outlined = draw_outline(set, set->face[key >> 16], (CGGlyph)key, px, limit, phase, box);
    if (*outlined) return scratch;
    // Bitmap faces (including color emoji) retain their original drawing path.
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
