// mesh_ps.hlsl — D3D12 port of mesh.frag (ps_6_3).
//
// The 3D pass's counterpart to quad_solid_ps. v_color is LINEAR light and
// already shaded; SRGB_ENCODE selects how it reaches the attachment and must
// match the 2D pipelines, or a fallback UNORM swapchain would show the 3D
// pass in a different colour space from the UI drawn over it.
//
// Root binding: identical mesh-pipeline root signature as mesh_vs —
// RootConstants(num32BitConstants=20, b0) plus root-descriptor SRV t0 (the
// vertex table, unused in this stage; kept so the PSO's stages share one
// signature).

#define RS \
    "RootConstants(num32BitConstants=20, b0, space=0), " \
    "SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)"

#ifndef SRGB_ENCODE
#define SRGB_ENCODE 0
#endif

struct PSIn {
    float4 color : COLOR0;    // linear light, already shaded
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