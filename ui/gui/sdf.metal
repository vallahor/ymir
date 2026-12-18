// Signed-distance fragment shader for the SDL3 GPU renderer (`gpu_shapes.zig`).
// Each quad passes its storage buffer slot in `uv.x`. Fragment coordinates are physical
// render-target pixels; commands hold absolute pixel geometry. Output is straight alpha
// to match SDL_BLENDMODE_BLEND.
#include <metal_stdlib>
using namespace metal;

struct Cmd {
    float4 geo;          // rect x,y,w,h | circle/ring/arc cx,cy,r,thick | capsule a,b | tri p0,p1
    float4 ext;          // tri p2 | arc start,sweep | image uv0,uv1 | dashed rect gap in ext.x
    float4 aux;          // linear p0,p1 | radial center,radius | shadow offset_x,offset_y,spread
    uint c0, c1;         // RGBA8: fill/gradient-start/shadow/tint and stroke/gradient-end
    float stroke;        // stroke width in px (0: none)
    float blur;          // shadow Gaussian sigma in px | group child smooth radius
    float param;         // capsule radius | dashed rect dash length
    uchar4 radii;        // rect corner radii tl,tr,br,bl in px (255 = pill)
    uchar4 kind;         // op, shape, fill, flags
    ushort first, count; // group child range in the command buffer
};

// Op
constant uint OP_SHAPE = 0;
constant uint OP_SHADOW = 1;
constant uint OP_IMAGE = 2;
constant uint OP_GLYPH = 3;   // atlas glyph: mask in the tint (param 0) or RGBA color (param 1)

// Shape
constant uint SH_RECT = 0;
constant uint SH_CIRCLE = 1;
constant uint SH_RING = 2;
constant uint SH_ARC = 3;
constant uint SH_CAPSULE = 4;
constant uint SH_TRIANGLE = 5;
constant uint SH_DIAMOND = 6;
constant uint SH_GROUP = 7;

// Fill
constant uint FILL_NONE = 0;
constant uint FILL_SOLID = 1;
constant uint FILL_LINEAR = 2;
constant uint FILL_RADIAL = 3;

// Flags:
//   bit 0: inset shadow
//   bits 1-2: stroke placement (0 inside, 1 center, 2 outside)
//   bit 3: dashed stroke (rects)
//   bits 4-5: group combine
constant uint COMB_UNION = 0;
constant uint COMB_SMOOTH = 1;
constant uint COMB_SUBTRACT = 2;
constant uint COMB_INTERSECT = 3;

struct In {
    float4 color [[user(locn0)]];
    float2 uv [[user(locn1)]];
    float4 pos [[position]];
};

struct Out {
    float4 color [[color(0)]];
};

float4 resolve_radii(uchar4 raw, float limit) {
    float4 clamped = min(float4(raw), float4(limit));
    return select(clamped, float4(limit), raw == uchar4(255));
}

float sd_rbox(float2 p, float2 h, float4 r) {
    float rad = p.x > 0.0 ? (p.y > 0.0 ? r.z : r.y) : (p.y > 0.0 ? r.w : r.x);
    float2 q = abs(p) - h + rad;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
}

float sd_capsule(float2 p, float2 a, float2 b, float r) {
    float2 pa = p - a;
    float2 ba = b - a;
    float t = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * t) - r;
}

float sd_triangle(float2 p, float2 p0, float2 p1, float2 p2) {
    float2 e0 = p1 - p0;
    float2 e1 = p2 - p1;
    float2 e2 = p0 - p2;
    float2 v0 = p - p0;
    float2 v1 = p - p1;
    float2 v2 = p - p2;
    float2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);
    float2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);
    float2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);
    float s = sign(e0.x * e2.y - e0.y * e2.x);
    float2 d0 = float2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));
    float2 d1 = float2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));
    float2 d2 = float2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));
    float2 d = min(min(d0, d1), d2);
    return -sqrt(d.x) * sign(d.y);
}

float sd_rhombus(float2 p, float2 b) {
    p = abs(p);
    float denom = max(dot(b, b), 1e-6);
    float h = clamp((b.x * (b.x - 2.0 * p.x) - b.y * (b.y - 2.0 * p.y)) / denom, -1.0, 1.0);
    float d = length(p - 0.5 * b * float2(1.0 - h, 1.0 + h));
    return d * sign(p.x * b.y + p.y * b.x - b.x * b.y);
}

// Arc of radius `ra` and half-thickness `rb` with round caps, starting at `a0` and sweeping
// `sweep` radians clockwise (y down).
float sd_arc(float2 p, float a0, float sweep, float ra, float rb) {
    float mid = a0 + sweep * 0.5;
    float cm = cos(mid);
    float sm = sin(mid);
    float2 q = float2(cm * p.x + sm * p.y, -sm * p.x + cm * p.y);
    q = float2(abs(q.y), q.x);
    float half_ang = min(abs(sweep), 2.0 * M_PI_F) * 0.5;
    float2 sc = float2(sin(half_ang), cos(half_ang));
    return ((sc.y * q.x > sc.x * q.y) ? length(q - sc * ra) : abs(length(q) - ra)) - rb;
}

// Symmetric dash coverage along each side and corner arc of a rounded rectangle.
float dash_cov(Cmd c, float2 p) {
    float2 h = c.geo.zw * 0.5;
    float2 q = p - c.geo.xy - h;
    float m = min(h.x, h.y);
    float4 r4 = resolve_radii(c.radii, m);
    float rad = q.x > 0.0 ? (q.y > 0.0 ? r4.z : r4.y) : (q.y > 0.0 ? r4.w : r4.x);
    float2 e = max(h - rad, 0.0);
    float2 a = abs(q);
    float s;
    if (a.x <= e.x && (a.y > e.y || h.y - a.y < h.x - a.x)) {
        s = q.x;
    } else if (a.y <= e.y) {
        s = q.y;
    } else {
        float2 k = a - e;
        s = (atan2(k.y, k.x) - M_PI_F * 0.25) * rad;
    }
    float gap = c.ext.x > 0.0 ? c.ext.x : c.param;
    float period = c.param + gap;
    float u = s - period * round(s / period);
    return saturate(c.param * 0.5 - abs(u) + 0.5);
}

float smin(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0) / k;
    return min(a, b) - h * h * k * 0.25;
}

float sd_prim(Cmd c, float2 p) {
    float4 g = c.geo;
    switch (uint(c.kind.y)) {
    case SH_RECT: {
        float2 h = g.zw * 0.5;
        float m = min(h.x, h.y);
        float4 r = resolve_radii(c.radii, m);
        return sd_rbox(p - g.xy - h, h, r);
    }
    case SH_CIRCLE:
        return length(p - g.xy) - g.z;
    case SH_RING:
        return abs(length(p - g.xy) - g.z) - g.w * 0.5;
    case SH_ARC:
        return sd_arc(p - g.xy, c.ext.x, c.ext.y, g.z, g.w * 0.5);
    case SH_CAPSULE:
        return sd_capsule(p, g.xy, g.zw, c.param);
    case SH_TRIANGLE:
        return sd_triangle(p, g.xy, g.zw, c.ext.xy);
    case SH_DIAMOND: {
        float2 h = g.zw * 0.5;
        return sd_rhombus(p - g.xy - h, h);
    }
    }
    return 1e9;
}

float sd(const device Cmd *cmds, Cmd c, float2 p) {
    if (uint(c.kind.y) != SH_GROUP) return sd_prim(c, p);
    float d = 1e9;
    for (uint k = 0; k < uint(c.count); k++) {
        Cmd ch = cmds[uint(c.first) + k];
        float dk = sd_prim(ch, p);
        uint comb = (uint(ch.kind.w) >> 4) & 3;
        if (k == 0) {
            d = dk;
        } else if (comb == COMB_SMOOTH && ch.blur > 0.0) {
            d = smin(d, dk, ch.blur);
        } else if (comb == COMB_SUBTRACT) {
            d = max(d, -dk);
        } else if (comb == COMB_INTERSECT) {
            d = max(d, dk);
        } else {
            d = min(d, dk);
        }
    }
    return d;
}

// Abramowitz & Stegun 7.1.26 (|error| < 1.5e-7).
float erf_approx(float x) {
    float s = sign(x);
    float a = abs(x);
    float t = 1.0 / (1.0 + 0.3275911 * a);
    float poly = (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t +
                  0.254829592) * t;
    float y = 1.0 - poly * exp(-a * a);
    return s * y;
}

// Coverage of a blurred edge at distance d: Gaussian sigma s, or 1px analytic AA when s <= 0.
float soft(float d, float s) {
    if (s <= 0.0) return saturate(0.5 - d);
    return 0.5 - 0.5 * erf_approx(d / (s * M_SQRT2_F));
}

float4 over(float4 top, float4 bottom) {
    return top + bottom * (1.0 - top.a);
}

float4 premul(float4 c, float cov) {
    float a = c.a * cov;
    return float4(c.rgb * a, a);
}

fragment Out main0(
    In in [[stage_in]],
    const device Cmd *cmds [[buffer(0)]],
    texture2d<float> tex [[texture(0)]],
    sampler smp [[sampler(0)]]
) {
    Cmd c = cmds[uint(in.uv.x + 0.5)];
    float2 p = in.pos.xy;
    uint op = c.kind.x;
    uint fill = c.kind.z;
    uint flags = c.kind.w;
    float4 c0 = unpack_unorm4x8_to_float(c.c0);
    float4 c1 = unpack_unorm4x8_to_float(c.c1);
    float4 res = 0.0;

    if (op == OP_SHADOW) {
        float d = sd(cmds, c, p - c.aux.xy);
        if ((flags & 1) != 0) {
            float inside = saturate(0.5 - sd(cmds, c, p));
            res = premul(c0, inside * (1.0 - soft(d + c.aux.z, c.blur)));
        } else {
            res = premul(c0, soft(d - c.aux.z, c.blur));
        }
    } else if (op == OP_GLYPH) {
        float2 size = max(c.geo.zw, float2(1e-6));
        float2 t = saturate((p - c.geo.xy) / size);
        float4 s = tex.sample(smp, mix(c.ext.xy, c.ext.zw, t));
        res = c.param > 0.5 ? premul(s, c0.a) : premul(c0, s.a);
    } else if (op == OP_IMAGE) {
        float2 size = max(c.geo.zw, float2(1e-6));
        float2 t = (p - c.geo.xy) / size;
        float4 s = tex.sample(smp, mix(c.ext.xy, c.ext.zw, t)) * c0;
        float2 h = c.geo.zw * 0.5;
        float4 r = resolve_radii(c.radii, min(h.x, h.y));
        float d = sd_rbox(p - c.geo.xy - h, h, r);
        res = premul(s, saturate(0.5 - d));
    } else {
        float d = sd(cmds, c, p);
        float4 fc = c0;
        if (fill == FILL_LINEAR) {
            float2 a = c.aux.xy;
            float2 ab = c.aux.zw - c.aux.xy;
            fc = mix(c0, c1, saturate(dot(p - a, ab) / max(dot(ab, ab), 1e-6)));
        } else if (fill == FILL_RADIAL) {
            fc = mix(c0, c1, saturate(length(p - c.aux.xy) / max(c.aux.z, 1e-6)));
        }
        float w = c.stroke;
        uint place = (flags >> 1) & 3;
        if (fill != FILL_NONE) {
            res = premul(fc, saturate(0.5 - d));
        }
        if (w > 0.0) {
            float ds = place == 0 ? abs(d + w * 0.5) - w * 0.5
                                  : (place == 1 ? abs(d) - w * 0.5 : abs(d - w * 0.5) - w * 0.5);
            float cov = saturate(0.5 - ds);
            if ((flags & 8) != 0 && uint(c.kind.y) == SH_RECT && c.param > 0.0) {
                cov *= dash_cov(c, p);
            }
            res = over(premul(c1, cov), res);
        }
    }

    res *= in.color.a;
    Out o;
    o.color = res.a > 0.0 ? float4(res.rgb / res.a, res.a) : float4(0.0);
    return o;
}
