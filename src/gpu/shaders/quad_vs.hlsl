// quad_vs.hlsl — D3D12 port of quad.vert (vs_6_3).
//
// Vertices arrive in y-down pixel coordinates (see src/ui/batcher.zig Vertex).
// With a standard positive-height viewport, clip-space y=-1 is framebuffer top
// and y=+1 is bottom, exactly like Vulkan's standard viewport. The screen
// transform maps y-down pixels directly: u_screen = (2/width, 2/height, -1, -1),
// so
//   clip = float4(a_pos * u_screen.xy + u_screen.zw, 0, 1)
// maps (0,0) -> (-1,-1) top-left and (w,h) -> (+1,+1) bottom-right.
// Scissor rectangles use the same y-down framebuffer coordinates.
//
// Color: a_color arrives sRGB-ENCODED (the u8 UI colors authored in
// src/editor). Everything downstream of here is LINEAR light, so the sRGB
// EOTF is applied once per vertex. u_output.x is the linear scale that places
// SDR white at the negotiated display level (1.0 in SDR; sdr_white_nits/80 on
// an scRGB HDR swapchain).
//
// D3D12 root binding (root signature embedded below, shared by every 2D
// graphics stage):
//   RootConstants num32BitConstants=14 @ b0 — the scalars of the Vulkan push
//     block: u_screen (bytes 0..15), u_output (bytes 16..31). The three
//     64-bit device-address slots (bytes 32..55) are DEAD here; in D3D12 the
//     tables arrive as root descriptors (SRV t0/t1/t2) instead of pointers.
//   SRV t0 = outlines (ByteAddressBuffer)  — unused by the 2D pipelines,
//   SRV t1 = prepared (ByteAddressBuffer)  — consumed by the text PS,
//   SRV t2 = jobs (ByteAddressBuffer)      — consumed by this VS.
//   All three bound as root descriptors (SetGraphicsRootShaderResourceView).

#define RS \
    "RootConstants(num32BitConstants=14, b0, space=0), " \
    "SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t1, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t2, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)"

// Root-constant cbuffer: bytes 0..31 of the 56-byte push block (bytes 32..55
// are the dead pointer slots, not declared here).
cbuffer Push : register(b0) {
    float4 u_screen;  // @0:  (2/w, 2/h, -1, -1)
    float4 u_output;  // @16: (luminance_scale, sharpen_k, 0, 0)
}

struct VSIn {
    float2 pos : POSITION0;   // bytes 0..7   of the 20-byte Vertex
    float2 uv : TEXCOORD0;    // bytes 8..15
    float4 color : COLOR0;    // bytes 16..19, R8G8B8A8_UNORM (hardware-converted)
};

struct VSOut {
    float2 uv : TEXCOORD0;
    float4 color : COLOR0;
    float4 pos : SV_Position;
};

// sRGB EOTF (IEC 61966-2-1), exact — not the 2.2 power approximation.
// Identical math to GLSL: step(y, x) is 1 when x >= y, lerp == mix.
float3 srgbToLinear(float3 s) {
    return lerp(s / 12.92, pow((s + 0.055) / 1.055, 2.4), step(0.04045, s));
}

[RootSignature(RS)]
VSOut VSMain(VSIn i) {
    VSOut o;
    o.uv = i.uv;
    // Alpha is a coverage/opacity fraction, never gamma-encoded: it stays as is.
    o.color = float4(srgbToLinear(i.color.rgb) * u_output.x, i.color.a);
    o.pos = float4(i.pos * u_screen.xy + u_screen.zw, 0.0, 1.0);
    return o;
}