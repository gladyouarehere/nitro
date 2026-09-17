// mesh_vs.hlsl — D3D12 port of mesh.vert (vs_6_3).
//
// Depth-tested 3D pass. There is no vertex input state: the mesh table
// arrives as a root-descriptor SRV (t0) and vertices are pulled by
// SV_VertexID (the index buffer still feeds the index, so vertex reuse is the
// hardware's as usual — identical to the Vulkan gl_VertexIndex pull).
//
// In Vulkan the vertex table's device address travels in this pass's push
// constants (offset 80 of the 88-byte MeshPushConstants block). In D3D12
// that pointer slot is dead: the mesh push block maps to
// RootConstants(num32BitConstants=20, b0) carrying only the scalars
// (u_view_projection @0, u_params @64), and the vertex table is SRV t0.
//
// u_view_projection is core/math's column-major Mat4 (`c: [4][4]f32`), the
// same 16 floats GLSL reads as a column-major mat4. HLSL float4x4 defaults to
// column-major cbuffer packing, so mul(u_view_projection, v) is the same math
// as the GLSL `u_view_projection * vec4(pos, 1)`.

#define RS \
    "RootConstants(num32BitConstants=20, b0, space=0), " \
    "SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)"

// The frozen 20-byte mesh Vertex from src/ui/mesh.zig: pos @0 (3 x f32),
// normal @12 (u32), color @16 (u32). Scalar members pack tightly.
struct MeshVertex {
    float px;
    float py;
    float pz;
    uint normal;
    uint color;
};

StructuredBuffer<MeshVertex> vertices : register(t0);

cbuffer Push : register(b0) {
    float4x4 u_view_projection;  // @0:  column-major, 64 bytes (c0..c3)
    float4 u_params;             // @64: x = linear luminance scale (1.0 in SDR), yzw = world-space light direction
}

struct VSOut {
    float4 color : COLOR0;
    float4 pos : SV_Position;
};

// GLSL unpackSnorm4x8: byte i of p -> signed component, clamped to [-1, 1]
// by division by 127.0. Byte 0 is x, matching packNormal in mesh.zig.
float4 UnpackSnorm4x8(uint p) {
    int4 b = int4((p & 0xffu), ((p >> 8) & 0xffu), ((p >> 16) & 0xffu), ((p >> 24) & 0xffu));
    b = (b << 24) >> 24;  // arithmetic shift sign-extends each byte
    return clamp(b / 127.0, -1.0, 1.0);
}

// GLSL unpackUnorm4x8: byte i of p -> component / 255.0. Byte 0 is r,
// matching packColor in mesh.zig.
float4 UnpackUnorm4x8(uint p) {
    return float4((p & 0xffu), ((p >> 8) & 0xffu), ((p >> 16) & 0xffu), ((p >> 24) & 0xffu)) / 255.0;
}

// sRGB EOTF (IEC 61966-2-1), exact — identical math to the GLSL.
float3 srgbToLinear(float3 s) {
    return lerp(s / 12.92, pow((s + 0.055) / 1.055, 2.4), step(0.04045, s));
}

[RootSignature(RS)]
VSOut VSMain(uint vid : SV_VertexID) {
    MeshVertex v = vertices[vid];
    float3 normal = normalize(UnpackSnorm4x8(v.normal).xyz);
    float4 color = UnpackUnorm4x8(v.color);
    float lambert = max(dot(normal, normalize(u_params.yzw)), 0.0);
    // Ambient floor so an unlit face is readable rather than black.
    float shade = 0.30 + 0.70 * lambert;
    VSOut o;
    o.color = float4(srgbToLinear(color.rgb) * shade * u_params.x, color.a);
    o.pos = mul(u_view_projection, float4(v.px, v.py, v.pz, 1.0));
    return o;
}