// CoreText owns the font data. No bytes from the system font catalog go to stb.
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#include <math.h>

// Slots stay valid until the renderer closes. Slot zero means a bundled face.
enum { point_min = 6, point_max = 160, kinds = 4,
       base_slots = kinds * (point_max - point_min + 1), face_limit = base_slots + 64,
       bitmap_side_max = 512, lookup_count = 4096 };
_Static_assert(lookup_count == (1 << 12), "hash indexes use the top 12 bits");
_Static_assert(face_limit < (1 << 11), "slot and Unicode scalar must fit the lookup key");
typedef struct {
    CTFontRef face[face_limit + 1];
    unsigned count;
    uint32_t code[lookup_count], glyph[lookup_count];
    uint64_t pair_code[lookup_count];
    float pair_em[lookup_count];
    uint8_t scratch[bitmap_side_max * bitmap_side_max];
} Faces;

Faces *ym_fonts_open(void) {
    Faces *set = calloc(1, sizeof(*set));
    if (set) set->count = base_slots;
    return set;
}

// Keep a stable slot per style and whole-point optical size. Display density changes
// the raster scale, not the font that supplies the outlines and advances.
unsigned ym_fonts_face(Faces *set, unsigned kind, unsigned points) {
    if (kind < 1 || kind > kinds || points < point_min || points > point_max) return 0;
    unsigned slot = (points - point_min) * kinds + kind;
    if (!set->face[slot]) @autoreleasepool {
        NSFont *font;
        switch (kind) {
            case 1: font = [NSFont systemFontOfSize:points weight:NSFontWeightRegular]; break;
            case 2: font = [NSFont systemFontOfSize:points weight:NSFontWeightSemibold]; break;
            case 4: font = [NSFont systemFontOfSize:points weight:NSFontWeightMedium]; break;
            default:
                font = [NSFont monospacedSystemFontOfSize:points weight:NSFontWeightRegular];
                break;
        }
        if (!font) return 0;
        set->face[slot] = (CTFontRef)CFRetain((CTFontRef)font);
    }
    return slot;
}

void ym_fonts_close(Faces *set) {
    for (unsigned i = 1; i <= set->count; ++i) if (set->face[i]) CFRelease(set->face[i]);
    free(set);
}

static uint32_t keep_glyph(Faces *set, unsigned base, CTFontRef font, CGGlyph glyph) {
    if (CFEqual(set->face[base], font)) return base << 16 | glyph;
    for (unsigned i = base_slots + 1; i <= set->count; ++i) {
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
            if (font && glyph) result = keep_glyph(set, slot, font, glyph);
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
        ? keep_glyph(set, slot, other, g[0]) : 0;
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

// Measure only positioning that this two-glyph run can actually draw. Substitutions,
// reordering, marks with offsets and changes of face need a shaper, not a pen adjustment.
static float pair_em(CTFontRef face, CGGlyph left, CGGlyph right, const uint32_t chars[2]) {
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:chars length:2 * sizeof(*chars)
            encoding:NSUTF32LittleEndianStringEncoding];
        if (!text) return 0;
        NSAttributedString *attr = [[NSAttributedString alloc] initWithString:text
            attributes:@{NSFontAttributeName: (NSFont *)face, NSLigatureAttributeName: @0}];
        CTLineRef line = CTLineCreateWithAttributedString((CFAttributedStringRef)attr);
        [attr release];
        [text release];
        if (!line) return 0;
        float adjustment = 0;
        CFArrayRef runs = CTLineGetGlyphRuns(line);
        if (CFArrayGetCount(runs) == 1 && CTLineGetGlyphCount(line) == 2) {
            CTRunRef run = CFArrayGetValueAtIndex(runs, 0);
            CTFontRef owner = CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
            CGGlyph glyphs[2];
            CGPoint positions[2];
            CTRunGetGlyphs(run, CFRangeMake(0, 2), glyphs);
            CTRunGetPositions(run, CFRangeMake(0, 2), positions);
            // CoreText can copy a descriptor when it disables ligatures. Compare the
            // resolved face and point size rather than attributes unrelated to the glyphs.
            CGFontRef base = CTFontCopyGraphicsFont(face, NULL);
            CGFontRef resolved = owner ? CTFontCopyGraphicsFont(owner, NULL) : NULL;
            bool same = base && resolved && CFEqual(base, resolved) &&
                CTFontGetSize(face) == CTFontGetSize(owner);
            if (resolved) CGFontRelease(resolved);
            if (base) CGFontRelease(base);
            if (same && !(CTRunGetStatus(run) & kCTRunStatusRightToLeft)
                && glyphs[0] == left && glyphs[1] == right && positions[0].x == 0
                && positions[0].y == 0 && positions[1].y == 0) {
                double advance = CTFontGetAdvancesForGlyphs(face, kCTFontOrientationHorizontal,
                    &left, NULL, 1);
                CGSize advances[2];
                CTRunGetAdvances(run, CFRangeMake(0, 2), advances);
                // An offset mark moves its origin, not the pen. Accept only a simple pair.
                if (fabs(positions[1].x - advances[0].width) < 0.0001)
                    adjustment = (advances[0].width - advance) / CTFontGetSize(face);
            }
        }
        CFRelease(line);
        return adjustment;
    }
}

// The immutable face and two single scalars determine the glyphs. Cache even zeroes.
float ym_fonts_pair(Faces *set, uint32_t left, uint32_t right,
                    uint32_t a, uint32_t b, unsigned px) {
    unsigned slot = left >> 16;
    if (!slot || slot != (right >> 16)) return 0;
    uint64_t key = (uint64_t)slot << 42 | (uint64_t)a << 21 | b;
    unsigned i = (key * UINT64_C(11400714819323198485)) >> 52;
    if (set->pair_code[i] != key) {
        set->pair_em[i] = pair_em(set->face[slot], (CGGlyph)left, (CGGlyph)right,
            (const uint32_t[]){a, b});
        set->pair_code[i] = key;
    }
    return set->pair_em[i] * px;
}

// The temporary bitmap has tightly packed rows, unlike the atlas subrectangle.
// Return its top-left offset in the renderer's downward-growing coordinates.
const uint8_t *ym_fonts_draw(Faces *set, uint32_t key, unsigned px, unsigned limit,
                   int16_t box[4]) {
    uint8_t *scratch = set->scratch;
    if (limit > bitmap_side_max) return NULL;
    // Keep advances in logical units, but rasterize the atlas mask at its device size.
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
