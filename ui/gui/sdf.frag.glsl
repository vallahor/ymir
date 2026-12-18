// Signed-distance fragment shader for the SDL3 GPU renderer on Vulkan (SPIR-V).
// It is the GLSL 450 form of `sdf.metal`: the same commands, constants and math, line for line.
// SDL3 GPU fragment bindings: set 2 holds the sampled textures, then the storage textures,
// then the storage buffers. Each quad passes its storage buffer slot in `uv.x`. Fragment
// coordinates are physical render-target pixels; output is straight alpha.
#version 450

// 80 bytes per command, std430: the field order and offsets of `Cmd` in `gpu_shapes.zig`.
struct Cmd {
    vec4 geo;     // offset 0
    vec4 ext;     // offset 16
    vec4 aux;     // offset 32
    uint c0;      // offset 48
    uint c1;      // offset 52
    float stroke; // offset 56
    float blur;   // offset 60
    float param;  // offset 64
    uint radii;   // offset 68: uchar4 tl,tr,br,bl
    uint kind;    // offset 72: uchar4 op, shape, fill, flags
    uint range;   // offset 76: ushort first, count
};

// Op
const uint OP_SHAPE = 0;
const uint OP_SHADOW = 1;
const uint OP_IMAGE = 2;
const uint OP_GLYPH = 3;

// Shape
const uint SH_RECT = 0;
const uint SH_CIRCLE = 1;
const uint SH_RING = 2;
const uint SH_ARC = 3;
const uint SH_CAPSULE = 4;
const uint SH_TRIANGLE = 5;
const uint SH_DIAMOND = 6;
const uint SH_GROUP = 7;

// Fill
const uint FILL_NONE = 0;
const uint FILL_SOLID = 1;
const uint FILL_LINEAR = 2;
const uint FILL_RADIAL = 3;

const uint COMB_UNION = 0;
const uint COMB_SMOOTH = 1;
const uint COMB_SUBTRACT = 2;
const uint COMB_INTERSECT = 3;

const float PI = 3.14159265358979323846;
const float SQRT2 = 1.41421356237309504880;

layout(set = 2, binding = 0) uniform sampler2D tex;
layout(std430, set = 2, binding = 1) readonly buffer Cmds {
    Cmd cmds[];
};

layout(location = 0) in vec4 in_color;
layout(location = 1) in vec2 in_uv;
layout(location = 0) out vec4 out_color;

uint byte_of(uint word, uint index) {
    return (word >> (index * 8u)) & 255u;
}

uint op_of(Cmd c) { return byte_of(c.kind, 0u); }
uint shape_of(Cmd c) { return byte_of(c.kind, 1u); }
uint fill_of(Cmd c) { return byte_of(c.kind, 2u); }
uint flags_of(Cmd c) { return byte_of(c.kind, 3u); }
uint first_of(Cmd c) { return c.range & 65535u; }
uint count_of(Cmd c) { return c.range >> 16; }

float saturate(float x) { return clamp(x, 0.0, 1.0); }
vec2 saturate(vec2 x) { return clamp(x, vec2(0.0), vec2(1.0)); }

// Half away from zero, as Metal `round`.
float round_away(float x) { return sign(x) * floor(abs(x) + 0.5); }

vec4 resolve_radii(uint raw, float limit) {
    vec4 r = vec4(byte_of(raw, 0u), byte_of(raw, 1u), byte_of(raw, 2u), byte_of(raw, 3u));
    vec4 clamped = min(r, vec4(limit));
    return mix(clamped, vec4(limit), equal(r, vec4(255.0)));
}

float sd_rbox(vec2 p, vec2 h, vec4 r) {
    float rad = p.x > 0.0 ? (p.y > 0.0 ? r.z : r.y) : (p.y > 0.0 ? r.w : r.x);
    vec2 q = abs(p) - h + rad;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
}

float sd_capsule(vec2 p, vec2 a, vec2 b, float r) {
    vec2 pa = p - a;
    vec2 ba = b - a;
    float t = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * t) - r;
}

float sd_triangle(vec2 p, vec2 p0, vec2 p1, vec2 p2) {
    vec2 e0 = p1 - p0;
    vec2 e1 = p2 - p1;
    vec2 e2 = p0 - p2;
    vec2 v0 = p - p0;
    vec2 v1 = p - p1;
    vec2 v2 = p - p2;
    vec2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);
    vec2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);
    vec2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);
    float s = sign(e0.x * e2.y - e0.y * e2.x);
    vec2 d0 = vec2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));
    vec2 d1 = vec2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));
    vec2 d2 = vec2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));
    vec2 d = min(min(d0, d1), d2);
    return -sqrt(d.x) * sign(d.y);
}

float sd_rhombus(vec2 p, vec2 b) {
    p = abs(p);
    float denom = max(dot(b, b), 1e-6);
    float h = clamp((b.x * (b.x - 2.0 * p.x) - b.y * (b.y - 2.0 * p.y)) / denom, -1.0, 1.0);
    float d = length(p - 0.5 * b * vec2(1.0 - h, 1.0 + h));
    return d * sign(p.x * b.y + p.y * b.x - b.x * b.y);
}

// Arc of radius `ra` and half-thickness `rb` with round caps, starting at `a0` and sweeping
// `sweep` radians clockwise (y down).
float sd_arc(vec2 p, float a0, float sweep, float ra, float rb) {
    float mid = a0 + sweep * 0.5;
    float cm = cos(mid);
    float sm = sin(mid);
    vec2 q = vec2(cm * p.x + sm * p.y, -sm * p.x + cm * p.y);
    q = vec2(abs(q.y), q.x);
    float half_ang = min(abs(sweep), 2.0 * PI) * 0.5;
    vec2 sc = vec2(sin(half_ang), cos(half_ang));
    return ((sc.y * q.x > sc.x * q.y) ? length(q - sc * ra) : abs(length(q) - ra)) - rb;
}

// Symmetric dash coverage along each side and corner arc of a rounded rectangle.
float dash_cov(Cmd c, vec2 p) {
    vec2 h = c.geo.zw * 0.5;
    vec2 q = p - c.geo.xy - h;
    float m = min(h.x, h.y);
    vec4 r4 = resolve_radii(c.radii, m);
    float rad = q.x > 0.0 ? (q.y > 0.0 ? r4.z : r4.y) : (q.y > 0.0 ? r4.w : r4.x);
    vec2 e = max(h - rad, 0.0);
    vec2 a = abs(q);
    float s;
    if (a.x <= e.x && (a.y > e.y || h.y - a.y < h.x - a.x)) {
        s = q.x;
    } else if (a.y <= e.y) {
        s = q.y;
    } else {
        vec2 k = a - e;
        s = (atan(k.y, k.x) - PI * 0.25) * rad;
    }
    float gap = c.ext.x > 0.0 ? c.ext.x : c.param;
    float period = c.param + gap;
    float u = s - period * round_away(s / period);
    return saturate(c.param * 0.5 - abs(u) + 0.5);
}

float smin(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0) / k;
    return min(a, b) - h * h * k * 0.25;
}

float sd_prim(Cmd c, vec2 p) {
    vec4 g = c.geo;
    switch (shape_of(c)) {
    case SH_RECT: {
        vec2 h = g.zw * 0.5;
        float m = min(h.x, h.y);
        vec4 r = resolve_radii(c.radii, m);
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
        vec2 h = g.zw * 0.5;
        return sd_rhombus(p - g.xy - h, h);
    }
    }
    return 1e9;
}

float sd(Cmd c, vec2 p) {
    if (shape_of(c) != SH_GROUP) return sd_prim(c, p);
    float d = 1e9;
    for (uint k = 0u; k < count_of(c); k++) {
        Cmd ch = cmds[first_of(c) + k];
        float dk = sd_prim(ch, p);
        uint comb = (flags_of(ch) >> 4) & 3u;
        if (k == 0u) {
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
    return 0.5 - 0.5 * erf_approx(d / (s * SQRT2));
}

vec4 over(vec4 top, vec4 bottom) {
    return top + bottom * (1.0 - top.a);
}

vec4 premul(vec4 c, float cov) {
    float a = c.a * cov;
    return vec4(c.rgb * a, a);
}

void main() {
    Cmd c = cmds[uint(in_uv.x + 0.5)];
    vec2 p = gl_FragCoord.xy;
    uint op = op_of(c);
    uint fill = fill_of(c);
    uint flags = flags_of(c);
    vec4 c0 = unpackUnorm4x8(c.c0);
    vec4 c1 = unpackUnorm4x8(c.c1);
    vec4 res = vec4(0.0);

    if (op == OP_SHADOW) {
        float d = sd(c, p - c.aux.xy);
        if ((flags & 1u) != 0u) {
            float inside = saturate(0.5 - sd(c, p));
            res = premul(c0, inside * (1.0 - soft(d + c.aux.z, c.blur)));
        } else {
            res = premul(c0, soft(d - c.aux.z, c.blur));
        }
    } else if (op == OP_GLYPH) {
        vec2 size = max(c.geo.zw, vec2(1e-6));
        vec2 t = saturate((p - c.geo.xy) / size);
        vec4 s = texture(tex, mix(c.ext.xy, c.ext.zw, t));
        res = c.param > 0.5 ? premul(s, c0.a) : premul(c0, s.a);
    } else if (op == OP_IMAGE) {
        vec2 size = max(c.geo.zw, vec2(1e-6));
        vec2 t = (p - c.geo.xy) / size;
        vec4 s = texture(tex, mix(c.ext.xy, c.ext.zw, t)) * c0;
        vec2 h = c.geo.zw * 0.5;
        vec4 r = resolve_radii(c.radii, min(h.x, h.y));
        float d = sd_rbox(p - c.geo.xy - h, h, r);
        res = premul(s, saturate(0.5 - d));
    } else {
        float d = sd(c, p);
        vec4 fc = c0;
        if (fill == FILL_LINEAR) {
            vec2 a = c.aux.xy;
            vec2 ab = c.aux.zw - c.aux.xy;
            fc = mix(c0, c1, saturate(dot(p - a, ab) / max(dot(ab, ab), 1e-6)));
        } else if (fill == FILL_RADIAL) {
            fc = mix(c0, c1, saturate(length(p - c.aux.xy) / max(c.aux.z, 1e-6)));
        }
        float w = c.stroke;
        uint place = (flags >> 1) & 3u;
        if (fill != FILL_NONE) {
            res = premul(fc, saturate(0.5 - d));
        }
        if (w > 0.0) {
            float ds = place == 0u ? abs(d + w * 0.5) - w * 0.5
                                   : (place == 1u ? abs(d) - w * 0.5 : abs(d - w * 0.5) - w * 0.5);
            float cov = saturate(0.5 - ds);
            if ((flags & 8u) != 0u && shape_of(c) == SH_RECT && c.param > 0.0) {
                cov *= dash_cov(c, p);
            }
            res = over(premul(c1, cov), res);
        }
    }

    res *= in_color.a;
    out_color = res.a > 0.0 ? vec4(res.rgb / res.a, res.a) : vec4(0.0);
}
