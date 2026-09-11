// text_vs.hlsl — D3D12 port of text.vert (vs_6_3).
//
// Analytic-glyph vertex stage. See quad_vs.hlsl for the pixel->clip transform
// and for why the sRGB EOTF is applied here rather than per fragment.
//
// In Vulkan the glyph job table is reached by device address pushed at offset
// 40 of the shared push-constant block. In D3D12 that pointer slot is dead:
// the job table arrives as a root-descriptor SRV (t2), read here as a raw
// ByteAddressBuffer. Job items are 32 bytes, exactly the std430 layout of
// `Job` in the GLSL: rect float4 @0, range uint4 @16
// (range.x = first curve, range.y = count, range.z = prepared output base,
// range.w = pad).
//
// This pipeline shares the 2D graphics root signature: RootConstants(14, b0),
// SRV t0 = outlines (unused here), SRV t1 = prepared (consumed by the PS),
// SRV t2 = jobs (consumed here).

#define RS \
    "RootConstants(num32BitConstants=14, b0, space=0), " \
    "SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t1, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t2, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)"

cbuffer Push : register(b0) {
    float4 u_screen;  // @0:  (2/w, 2/h, -1, -1)
    float4 u_output;  // @16: (luminance_scale, sharpen_k, 0, 0)
}

ByteAddressBuffer jobs : register(t2);

struct VSIn {
    float2 pos : POSITION0;   // glyph rect corner, y-down pixels
    float2 uv : TEXCOORD0;    // .x = glyph-job index, .y/.z/.w ignored
    float4 color : COLOR0;    // sRGB-encoded RGBA
};

struct VSOut {
    float2 position : TEXCOORD0;      // pixel space relative to the job rect
    float4 color : COLOR0;            // linear light
    nointerpolation uint2 range : TEXCOORD1;  // .x = prepared base, .y = count
    float4 pos : SV_Position;
};

// sRGB EOTF (IEC 61966-2-1), exact — identical math to the GLSL.
float3 srgbToLinear(float3 s) {
    return lerp(s / 12.92, pow((s + 0.055) / 1.055, 2.4), step(0.04045, s));
}

[RootSignature(RS)]
VSOut VSMain(VSIn i, uint vid : SV_VertexID) {
    uint job = (uint)i.uv.x;
    float4 rect = asfloat(jobs.Load4(job * 32 + 0));
    uint4 range = jobs.Load4(job * 32 + 16);
    uint corner = vid & 3u;
    float2 side = float2((corner == 1u || corner == 2u) ? 1.0 : -1.0,
                         (corner >= 2u) ? 1.0 : -1.0);
    float2 pos = i.pos + side;
    VSOut o;
    o.position = pos - rect.xy;
    o.range = uint2(range.z, range.y);
    o.color = float4(srgbToLinear(i.color.rgb) * u_output.x, i.color.a);
    o.pos = float4(pos * u_screen.xy + u_screen.zw, 0.0, 1.0);
    return o;
}