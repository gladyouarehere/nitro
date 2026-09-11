// text_ps.hlsl — D3D12 port of quad_text.frag (ps_6_3).
//
// Exact signed box-filter area of Bezier outlines. No texture, distance field,
// flattening tolerance, or fixed-resolution representation is involved. The
// coverage math below is a line-for-line port of quad_text.frag and must stay
// numerically identical to it (and to the glyph_cs.hlsl prepass that feeds
// the prepared-curve table).
//
// v_color arrives as LINEAR light (text_vs applied the sRGB EOTF), and the
// analytic coverage is a true geometric area, so the alpha blend the hardware
// performs is a physically correct linear-light composite. SRGB_ENCODE says
// how linear light reaches the attachment (specialization constant 0 in GLSL):
//   0 (default build)  — passthrough: the attachment encodes for us.
//   1 (-D SRGB_ENCODE=1 build) — legacy UNORM attachment; OETF applied here.
//
// Root binding: shared 2D graphics root signature. In Vulkan the prepared-
// curve table arrived via the device address at push offset 48; in D3D12 it
// arrives as root-descriptor SRV t1, read as a raw ByteAddressBuffer.
// Prepared items are 64 bytes, the std430 layout of `Prepared`:
//   x @0 (curve polynomial, x axis), y @16 (y axis), bounds @32 (lo, hi),
//   meta @48 (degree, 0, 0, 0 — unused in this stage).
// u_output.y is the coverage sharpening dial (see sharpen); .x is the
// luminance scale the vertex stage already applied to the colour.

#define RS \
    "RootConstants(num32BitConstants=14, b0, space=0), " \
    "SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t1, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t2, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)"

#ifndef SRGB_ENCODE
#define SRGB_ENCODE 0
#endif

// Root-constant cbuffer: bytes 0..31 of the 56-byte push block. The
// u_screen member is declared to hold its byte offset (16) for u_output; this
// stage only reads u_output.y.
cbuffer Push : register(b0) {
    float4 u_screen_unused;  // @0:  u_screen, unused in the fragment stage
    float4 u_output;         // @16: (luminance_scale, sharpen_k, 0, 0)
}

ByteAddressBuffer prepared : register(t1);

struct PSIn {
    float2 position : TEXCOORD0;
    float4 color : COLOR0;
    nointerpolation uint2 range : TEXCOORD1;  // .x = prepared base, .y = count
};

float value(float4 p, float t) { return ((p.w * t + p.z) * t + p.y) * t + p.x; }

float cubeRoot(float x) { return sign(x) * pow(abs(x), 1.0 / 3.0); }

int roots(float4 p, out float3 r) {
    r = float3(0, 0, 0);
    float scale = max(max(abs(p.y), abs(p.z)), abs(p.w));
    if (abs(p.w) <= scale * 1e-6) {
        if (abs(p.z) <= scale * 1e-6) {
            if (abs(p.y) < 1e-12) return 0;
            r.x = -p.x / p.y;
            return 1;
        }
        float d = p.y * p.y - 4 * p.z * p.x;
        if (d < 0) return 0;
        float q = -0.5 * (p.y + (p.y >= 0 ? 1 : -1) * sqrt(d));
        if (abs(q) < 1e-12) { r.x = -p.y / (2 * p.z); return 1; }
        r.x = q / p.z;
        r.y = p.x / q;
        return 2;
    }
    float3 a = p.xyz / p.w;
    float q = (3 * a.y - a.z * a.z) / 9;
    float s = (9 * a.z * a.y - 27 * a.x - 2 * a.z * a.z * a.z) / 54;
    float d = q * q * q + s * s;
    if (d >= 0) {
        r.x = cubeRoot(s + sqrt(d)) + cubeRoot(s - sqrt(d)) - a.z / 3;
        return 1;
    }
    float theta = acos(clamp(s / sqrt(-q * q * q), -1, 1));
    r = 2 * sqrt(-q) * cos((float3(theta, theta, theta) +
                            float3(0, 6.28318530718, 12.56637061436)) / 3) - a.z / 3;
    return 3;
}

float4 interval(float4 p, float a, float h) {
    return float4(value(p, a), (p.y + 2 * p.z * a + 3 * p.w * a * a) * h,
                  (p.z + 3 * p.w * a) * h * h, p.w * h * h * h);
}

float integrate(float4 x, float4 y, float a, float b) {
    // Change variable before integrating, avoiding subtraction of two large
    // antiderivatives when zoom makes the contributing interval very short.
    x = interval(x, a, b - a);
    y = interval(y, a, b - a);
    return x.x * y.y + (2 * x.x * y.z + x.y * y.y) / 2 +
           (3 * x.x * y.w + 2 * x.y * y.z + x.z * y.y) / 3 +
           (3 * x.y * y.w + 2 * x.z * y.z + x.w * y.y) / 4 +
           (3 * x.z * y.w + 2 * x.w * y.z) / 5 + x.w * y.w / 2;
}

// Prepared item at `item` (byte stride 64). Numerically identical to the GLSL.
float area(uint item, float2 origin) {
    float4 x = asfloat(prepared.Load4(item * 64 + 0));
    float4 y = asfloat(prepared.Load4(item * 64 + 16));
    float4 bounds = asfloat(prepared.Load4(item * 64 + 32));
    if (bounds.w <= origin.y || bounds.y >= origin.y + 1 || bounds.z <= origin.x) return 0;
    x.x -= origin.x;
    y.x -= origin.y;
    float cuts[14];
    cuts[0] = 0;
    cuts[1] = 1;
    int n = 2;
    float3 r;
    for (int edge = 0; edge < 4; edge++) {
        // Curves wholly right of this pixel contribute a clipped dy, so
        // their x roots cannot affect the integral.
        if (edge >= 2 && bounds.x >= origin.x + 1) break;
        float4 p = edge < 2 ? y : x;
        p.x -= (float)(edge & 1);
        int count = roots(p, r);
        for (int k = 0; k < count; k++)
            if (r[k] > 0 && r[k] < 1) cuts[n++] = r[k];
    }
    for (int i = 1; i < n; i++) {
        float t = cuts[i];
        int j = i;
        while (j > 0 && cuts[j - 1] > t) { cuts[j] = cuts[j - 1]; j--; }
        cuts[j] = t;
    }
    float sum = 0;
    for (int i = 1; i < n; i++) {
        float a = cuts[i - 1], b = cuts[i], mid = (a + b) * 0.5;
        float ym = value(y, mid);
        if (ym <= 0 || ym >= 1) continue;
        float xm = value(x, mid);
        if (xm <= 0) continue;
        sum += xm >= 1 ? value(y, b) - value(y, a) : integrate(x, y, a, b);
    }
    return sum;
}

float3 linearToSrgb(float3 l) {
    l = clamp(l, 0.0, 1.0);
    return lerp(l * 12.92, 1.055 * pow(l, 1.0 / 2.4) - 0.055, step(0.0031308, l));
}

float3 encodeOutput(float3 l) { return (SRGB_ENCODE == 1) ? linearToSrgb(l) : l; }

// Coverage sharpening. Exact area is geometrically right and, without
// grid-fitting, visually soft: a 1.5px stem at a fractional position spreads
// its ink over three partially covered pixels, and the eye reads the gradient
// rather than the edge. A hinting engine fixes this by moving the outline
// onto the pixel grid; that is exactly what this renderer refuses to do, so
// instead the coverage curve is bent.
//
// The curve is a = a^2 / (a^2 + (1-a)^2): an S fixed at 0, 0.5 and 1, so total
// ink is preserved for a symmetric distribution and only its CONCENTRATION
// changes. `k` (u_output.y) blends between exact area (0) and that S (1), so
// the geometric truth is always one push constant away.
float sharpen(float a, float k) {
    if (k <= 0.0) return a;
    float b = 1.0 - a;
    float s = (a * a) / max(a * a + b * b, 1e-6);
    return lerp(a, s, k);
}

[RootSignature(RS)]
float4 PSMain(PSIn i) : SV_Target0 {
    float coverage = 0;
    float2 origin = i.position - float2(0.5, 0.5);
    for (uint k = 0; k < i.range.y; k++)
        coverage += area(i.range.x + k, origin);
    float alpha = sharpen(clamp(abs(coverage), 0.0, 1.0), u_output.y);
    return float4(encodeOutput(i.color.rgb), i.color.a * alpha);
}