// quad_solid_ps.hlsl — D3D12 port of quad_solid.frag (ps_6_3).
//
// Solid-color quads (cursor, selection, panel fills). UV is ignored; every
// quad is a flat v_color rectangle.
//
// v_color is LINEAR light (quad_vs applied the sRGB EOTF). SRGB_ENCODE
// selects how it reaches the attachment (specialization constant 0 in GLSL):
//   0 (default build)  — passthrough: an _SRGB-format attachment applies the
//       sRGB OETF in hardware, and an scRGB float attachment stores linear
//       light directly. Hardware blending happens in linear light either way.
//   1 (-D SRGB_ENCODE=1 build) — legacy UNORM attachment with no hardware
//       transfer function; the OETF is applied here, so blending happens in
//       encoded space exactly as it did before HDR support landed.
//
// Root binding: identical shared 2D graphics root signature as the VS —
// RootConstants(14, b0) plus root-descriptor SRVs t0/t1/t2. This stage uses
// none of the root constants or SRVs; the signature is kept uniform across
// the PSO's stages.

#define RS \
    "RootConstants(num32BitConstants=14, b0, space=0), " \
    "SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t1, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t2, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)"

#ifndef SRGB_ENCODE
#define SRGB_ENCODE 0
#endif

struct PSIn {
    float2 uv : TEXCOORD0;    // ignored
    float4 color : COLOR0;    // linear light
};

float3 linearToSrgb(float3 l) {
    l = clamp(l, 0.0, 1.0);
    return lerp(l * 12.92, 1.055 * pow(l, 1.0 / 2.4) - 0.055, step(0.0031308, l));
}

[RootSignature(RS)]
float4 PSMain(PSIn i) : SV_Target0 {
    float3 rgb = (SRGB_ENCODE == 1) ? linearToSrgb(i.color.rgb) : i.color.rgb;
    return float4(rgb, i.color.a);
}