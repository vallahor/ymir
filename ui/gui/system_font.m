// CoreText owns the font data. No bytes from the system font catalog go to stb.
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#include <math.h>

int ym_system_reduce_motion(void) {
    @autoreleasepool {
        return [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
    }
}

// Slots stay valid until the renderer closes. Slot zero means a bundled face.
enum { point_min = 6, point_max = 160, kinds = 4,
       base_slots = kinds * (point_max - point_min + 1), face_limit = base_slots + 64,
       bitmap_side_max = 512, lookup_count = 4096 };
_Static_assert(lookup_count == (1 << 12), "hash indexes use the top 12 bits");
_Static_assert(face_limit < (1 << 11), "slot and Unicode scalar must fit the lookup key");
typedef struct {
    CTFontRef face[face_limit + 1];
    unsigned count;
    CGColorSpaceRef srgb;
    CGColorSpaceRef gray;
    char ui_family[128];
    char code_family[128];
    bool ui_missing;
    bool code_missing;
    uint32_t code[lookup_count], glyph[lookup_count];
    uint32_t advance_key[lookup_count];
    double advance_em[lookup_count];
    uint64_t advance_hits;
    uint64_t advance_misses;
    uint64_t pair_code[lookup_count];
    float pair_em[lookup_count];
    uint8_t scratch[bitmap_side_max * bitmap_side_max * 4];
} Faces;

Faces *ym_fonts_open(void) {
    Faces *set = calloc(1, sizeof(*set));
    if (set) {
        set->count = base_slots;
        set->srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!set->srgb) set->srgb = CGColorSpaceCreateDeviceRGB();
        set->gray = CGColorSpaceCreateDeviceGray();
    }
    return set;
}

static CTFontRef open_family_font(const char *family, double points, double weight) {
    NSString *name = [NSString stringWithUTF8String:family];
    if (!name || name.length == 0) return NULL;
    NSDictionary *traits = @{ (id)kCTFontWeightTrait: @(weight) };
    NSDictionary *attrs = @{
        (id)kCTFontFamilyNameAttribute: name,
        (id)kCTFontTraitsAttribute: traits,
    };
    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((CFDictionaryRef)attrs);
    if (!desc) return NULL;
    CTFontRef font = CTFontCreateWithFontDescriptor(desc, points, NULL);
    CFRelease(desc);
    if (!font) return NULL;
    CFStringRef resolved = CTFontCopyFamilyName(font);
    bool matched = resolved &&
        [(NSString *)resolved caseInsensitiveCompare:name] == NSOrderedSame;
    if (resolved) CFRelease(resolved);
    if (!matched) {
        CFRelease(font);
        return NULL;
    }
    return font;
}

static void clear_face_group(Faces *set, bool code) {
    for (unsigned p = point_min; p <= point_max; ++p) {
        for (unsigned k = 1; k <= kinds; ++k) {
            bool is_code = (k == 3);
            if (is_code != code) continue;
            unsigned slot = (p - point_min) * kinds + k;
            if (set->face[slot]) {
                CFRelease(set->face[slot]);
                set->face[slot] = NULL;
            }
        }
    }
    for (unsigned i = base_slots + 1; i <= set->count; ++i) {
        if (set->face[i]) {
            CFRelease(set->face[i]);
            set->face[i] = NULL;
        }
    }
    set->count = base_slots;
    memset(set->code, 0, sizeof(set->code));
    memset(set->glyph, 0, sizeof(set->glyph));
    memset(set->advance_key, 0, sizeof(set->advance_key));
    memset(set->advance_em, 0, sizeof(set->advance_em));
    memset(set->pair_code, 0, sizeof(set->pair_code));
    memset(set->pair_em, 0, sizeof(set->pair_em));
}

// Update the UI or code font family. Returns bit 0 = found (or system), bit 1 = changed.
unsigned ym_fonts_set_family(Faces *set, bool code, const uint8_t *bytes, unsigned len) {
    if (!set) return 1;
    char next[128];
    unsigned copy_len = len < 127 ? len : 127;
    if (copy_len > 0 && bytes) memcpy(next, bytes, copy_len);
    next[copy_len] = '\0';
    char *dst = code ? set->code_family : set->ui_family;
    bool *missing = code ? &set->code_missing : &set->ui_missing;
    if (strcmp(dst, next) == 0) return *missing ? 0u : 1u;
    memcpy(dst, next, copy_len + 1);
    clear_face_group(set, code);
    if (copy_len == 0) {
        *missing = false;
        return 3u;
    }
    @autoreleasepool {
        CTFontRef probe = open_family_font(dst, 14.0, 0.0);
        if (probe) {
            CFRelease(probe);
            *missing = false;
            return 3u;
        }
        *missing = true;
        return 2u;
    }
}

// Keep a stable slot per style and whole-point optical size. Display density changes
// the raster scale, not the font that supplies the outlines and advances.
unsigned ym_fonts_face(Faces *set, unsigned kind, unsigned points) {
    if (kind < 1 || kind > kinds || points < point_min || points > point_max) return 0;
    unsigned slot = (points - point_min) * kinds + kind;
    if (!set->face[slot]) @autoreleasepool {
        CTFontRef custom = NULL;
        if (kind == 3) {
            if (set->code_family[0] != '\0' && !set->code_missing) {
                custom = open_family_font(set->code_family, points, 0.0);
            }
        } else if (set->ui_family[0] != '\0' && !set->ui_missing) {
            double weight = kind == 2 ? 0.3 : (kind == 4 ? 0.23 : 0.0);
            custom = open_family_font(set->ui_family, points, weight);
        }
        if (custom) {
            set->face[slot] = custom;
            return slot;
        }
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
    if (set->srgb) CGColorSpaceRelease(set->srgb);
    if (set->gray) CGColorSpaceRelease(set->gray);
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
    unsigned slot = key >> 16;
    if (!slot || slot > face_limit || !set->face[slot]) return 0;
    unsigned i = (key * 2654435761u) >> 20;
    if (set->advance_key[i] != key) {
        CTFontRef f = set->face[slot];
        CGGlyph g = (CGGlyph)key;
        set->advance_em[i] = CTFontGetAdvancesForGlyphs(
            f, kCTFontOrientationHorizontal, &g, NULL, 1) / CTFontGetSize(f);
        set->advance_key[i] = key;
        set->advance_misses += 1;
    } else {
        set->advance_hits += 1;
    }
    return (float)(set->advance_em[i] * px);
}

void ym_fonts_advance_stats(const Faces *set, uint64_t *hits, uint64_t *misses) {
    *hits = set ? set->advance_hits : 0;
    *misses = set ? set->advance_misses : 0;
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

// Rasterize the selected optical face with native CoreText smoothing and subpixel
// positioning into an 8-bit DeviceGray white-on-black bitmap. CoreGraphics enables
// Apple's native optical stem weighting only on Gray/RGB contexts (not kCGImageAlphaOnly).
static bool draw_outline(Faces *set, CTFontRef face, CGGlyph glyph, unsigned px,
                         unsigned limit, unsigned phase, int16_t box[4]) {
    if ((CTFontGetSymbolicTraits(face) & kCTFontColorGlyphsTrait) != 0) return false;
    if (!set->gray) return false;
    CGFloat base_size = CTFontGetSize(face);
    if (base_size <= 0) return false;
    CGFloat scale = (CGFloat)px / base_size;
    CGRect raw = CTFontGetBoundingRectsForGlyphs(
        face, kCTFontOrientationHorizontal, &glyph, NULL, 1
    );
    if (CGRectIsEmpty(raw)) return false;
    const CGFloat pad = 2.0, shift = phase * 0.25;
    CGFloat x = floor(CGRectGetMinX(raw) * scale + shift - pad);
    CGFloat y = floor(CGRectGetMinY(raw) * scale - pad);
    CGFloat w = ceil(CGRectGetMaxX(raw) * scale + shift + pad) - x;
    CGFloat h = ceil(CGRectGetMaxY(raw) * scale + pad) - y;
    if (!(w > 0 && h > 0 && w <= limit && h <= limit && fabs(x) < 32767 && fabs(y + h) < 32767)) {
        return false;
    }
    size_t width = (size_t)w, height = (size_t)h;
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, width, height, 8, 0, set->gray, (CGBitmapInfo)kCGImageAlphaNone
    );
    if (!ctx) return false;
    uint8_t *sample = CGBitmapContextGetData(ctx);
    size_t stride = CGBitmapContextGetBytesPerRow(ctx);
    memset(sample, 0, height * stride);
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsFontSmoothing(ctx, true);
    CGContextSetShouldSmoothFonts(ctx, true);
    CGContextSetAllowsFontSubpixelPositioning(ctx, true);
    CGContextSetShouldSubpixelPositionFonts(ctx, true);
    CGContextSetAllowsFontSubpixelQuantization(ctx, false);
    CGContextSetShouldSubpixelQuantizeFonts(ctx, false);
    CGContextSetGrayFillColor(ctx, 1.0, 1.0);
    CGContextTranslateCTM(ctx, shift - x, -y);
    CGContextScaleCTM(ctx, scale, scale);
    CGPoint pos = {0, 0};
    CTFontDrawGlyphs(face, &glyph, &pos, 1, ctx);
    for (size_t row = 0; row < height; ++row) {
        memcpy(set->scratch + row * width, sample + row * stride, width);
    }
    box[0] = (int16_t)x;
    box[1] = (int16_t)-(y + h);
    box[2] = (int16_t)w;
    box[3] = (int16_t)h;
    CGContextRelease(ctx);
    return true;
}

enum { draw_alpha = 0, draw_outline_mask = 1, draw_rgba = 2 };

static void unpremultiply_rgba(uint8_t *pixels, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        uint8_t *p = pixels + i * 4;
        uint8_t a = p[3];
        if (a == 0) {
            p[0] = p[1] = p[2] = 0;
        } else if (a < 255) {
            unsigned r = ((unsigned)p[0] * 255u + (unsigned)(a / 2u)) / a;
            unsigned g = ((unsigned)p[1] * 255u + (unsigned)(a / 2u)) / a;
            unsigned b = ((unsigned)p[2] * 255u + (unsigned)(a / 2u)) / a;
            p[0] = r > 255u ? 255u : (uint8_t)r;
            p[1] = g > 255u ? 255u : (uint8_t)g;
            p[2] = b > 255u ? 255u : (uint8_t)b;
        }
    }
}

// The temporary bitmap has tightly packed rows, unlike the atlas subrectangle.
// Return its top-left offset in the renderer's downward-growing coordinates.
const uint8_t *ym_fonts_draw(Faces *set, uint32_t key, unsigned px, unsigned limit,
                   unsigned phase, uint8_t *format, int16_t box[4]) {
    uint8_t *scratch = set->scratch;
    unsigned slot = key >> 16;
    if (!slot || slot > face_limit || !set->face[slot]) return NULL;
    if (limit > bitmap_side_max || phase >= 4) return NULL;
    CTFontRef base = set->face[slot];
    if (draw_outline(set, base, (CGGlyph)key, px, limit, phase, box)) {
        *format = draw_outline_mask;
        return scratch;
    }
    bool is_color = (CTFontGetSymbolicTraits(base) & kCTFontColorGlyphsTrait) != 0;
    CTFontRef f = CTFontCreateCopyWithAttributes(base, px, NULL, NULL);
    if (!f) return NULL;
    CGGlyph g = (CGGlyph)key;
    CGRect r = CTFontGetBoundingRectsForGlyphs(f, kCTFontOrientationHorizontal, &g, NULL, 1);
    bool drawn = false;
    if (!CGRectIsEmpty(r)) {
        double x = floor(CGRectGetMinX(r)) - 1, y = floor(CGRectGetMinY(r)) - 1;
        double w = ceil(CGRectGetMaxX(r)) + 1 - x, h = ceil(CGRectGetMaxY(r)) + 1 - y;
        if (w > 0 && h > 0 && w <= limit && h <= limit && fabs(x) < 32767 && fabs(y+h) < 32767) {
            size_t width = (size_t)w, height = (size_t)h;
            if (is_color) {
                memset(scratch, 0, width * height * 4);
                CGContextRef ctx = set->srgb ? CGBitmapContextCreate(
                    scratch, width, height, 8, width * 4, set->srgb,
                    (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
                ) : NULL;
                if (ctx) {
                    CGContextSetAllowsAntialiasing(ctx, true);
                    CGContextSetShouldAntialias(ctx, true);
                    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                    CGPoint pos = {-x, -y};
                    CTFontDrawGlyphs(f, &g, &pos, 1, ctx);
                    CGContextRelease(ctx);
                    unpremultiply_rgba(scratch, width * height);
                    box[0] = (int16_t)x; box[1] = (int16_t)-(y+h);
                    box[2] = (int16_t)w; box[3] = (int16_t)h;
                    *format = draw_rgba;
                    drawn = true;
                }
            } else {
                memset(scratch, 0, width * height);
                CGContextRef ctx = CGBitmapContextCreate(
                    scratch, width, height, 8, width, NULL, (CGBitmapInfo)kCGImageAlphaOnly
                );
                if (ctx) {
                    CGContextSetShouldSmoothFonts(ctx, false);
                    CGPoint pos = {-x, -y};
                    CTFontDrawGlyphs(f, &g, &pos, 1, ctx);
                    CGContextRelease(ctx);
                    box[0] = (int16_t)x; box[1] = (int16_t)-(y+h);
                    box[2] = (int16_t)w; box[3] = (int16_t)h;
                    *format = draw_alpha;
                    drawn = true;
                }
            }
        }
    }
    CFRelease(f);
    return drawn ? scratch : NULL;
}

typedef struct {
    char *name;
    bool mono;
} FontCatalogItem;

typedef struct {
    FontCatalogItem *items;
    unsigned count;
} FontCatalog;

static int compare_catalog_item(const void *a, const void *b) {
    const FontCatalogItem *x = (const FontCatalogItem *)a;
    const FontCatalogItem *y = (const FontCatalogItem *)b;
    return strcasecmp(x->name, y->name);
}

FontCatalog *ym_fonts_catalog_open(void) {
    @autoreleasepool {
        CTFontCollectionRef col = CTFontCollectionCreateFromAvailableFonts(NULL);
        if (!col) return NULL;
        CFArrayRef descs = CTFontCollectionCreateMatchingFontDescriptors(col);
        CFRelease(col);
        if (!descs) return NULL;
        NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionary];
        CFIndex total = CFArrayGetCount(descs);
        for (CFIndex i = 0; i < total; ++i) {
            CTFontDescriptorRef d = (CTFontDescriptorRef)CFArrayGetValueAtIndex(descs, i);
            CFStringRef fam = CTFontDescriptorCopyAttribute(d, kCTFontFamilyNameAttribute);
            if (!fam) continue;
            NSString *ns = (NSString *)fam;
            if (ns.length > 0 && [ns characterAtIndex:0] != '.') {
                bool mono = false;
                CFDictionaryRef traits = CTFontDescriptorCopyAttribute(d, kCTFontTraitsAttribute);
                if (traits) {
                    CFNumberRef sym = CFDictionaryGetValue(traits, kCTFontSymbolicTrait);
                    if (sym) {
                        uint32_t bits = 0;
                        CFNumberGetValue(sym, kCFNumberSInt32Type, &bits);
                        mono = (bits & kCTFontMonoSpaceTrait) != 0;
                    }
                    CFRelease(traits);
                }
                NSNumber *prev = seen[ns];
                if (!prev || (!prev.boolValue && mono)) {
                    seen[ns] = @(mono);
                }
            }
            CFRelease(fam);
        }
        CFRelease(descs);

        FontCatalog *cat = calloc(1, sizeof(*cat));
        if (!cat) return NULL;
        unsigned cap = (unsigned)seen.count;
        if (cap > 4096) cap = 4096;
        if (cap > 0) {
            cat->items = calloc(cap, sizeof(*cat->items));
            if (!cat->items) {
                free(cat);
                return NULL;
            }
            for (NSString *key in seen) {
                if (cat->count >= cap) break;
                const char *utf8 = [key UTF8String];
                if (!utf8 || utf8[0] == '\0') continue;
                char *copy = strdup(utf8);
                if (!copy) continue;
                cat->items[cat->count].name = copy;
                cat->items[cat->count].mono = seen[key].boolValue;
                cat->count += 1;
            }
            qsort(cat->items, cat->count, sizeof(*cat->items), compare_catalog_item);
        }
        return cat;
    }
}

unsigned ym_fonts_catalog_count(const FontCatalog *cat) {
    return cat ? cat->count : 0;
}

const char *ym_fonts_catalog_name(const FontCatalog *cat, unsigned index) {
    if (!cat || index >= cat->count) return NULL;
    return cat->items[index].name;
}

bool ym_fonts_catalog_mono(const FontCatalog *cat, unsigned index) {
    if (!cat || index >= cat->count) return false;
    return cat->items[index].mono;
}

void ym_fonts_catalog_close(FontCatalog *cat) {
    if (!cat) return;
    for (unsigned i = 0; i < cat->count; ++i) free(cat->items[i].name);
    free(cat->items);
    free(cat);
}
