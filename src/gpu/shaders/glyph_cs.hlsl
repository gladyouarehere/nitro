// glyph_cs.hlsl — D3D12 port of glyph.comp (cs_6_3).
//
// Analytic-glyph preparation. Every buffer this stage touches in Vulkan is
// reached through 64-bit device addresses pushed in the resource table
// (offsets 32/40/48 of the shared push-constant block) — no descriptor set.
// In D3D12 those pointer slots are dead: the tables arrive as root
// descriptors:
//   SRV t0 = outlines  (ByteAddressBuffer, read-only curve table)
//   SRV t1 = jobs      (ByteAddressBuffer, read-only job table)
//   UAV u0 = prepared  (RWByteAddressBuffer, write-only output)
//
// Buffer layouts are the std430 layouts of the GLSL structs, byte-for-byte:
//   Curve    48 bytes: p0 @0, p1 @8, p2 @16, p3 @24 (float2 each), meta @32 (uint4)
//   Job      32 bytes: rect @0 (float4), range @16 (uint4: first, count, output, pad)
//   Prepared 64 bytes: x @0, y @16, bounds @32 (float4 each), meta @48 (uint4)
//
// Dispatch: one workgroup per job, 64 threads, matching local_size_x=64.

#define RS \
    "SRV(t0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "SRV(t1, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE), " \
    "UAV(u0, space=0, flags=DATA_STATIC_WHILE_SET_AT_EXECUTE)"

ByteAddressBuffer outlines : register(t0);
ByteAddressBuffer jobs : register(t1);
RWByteAddressBuffer prepared : register(u0);

[RootSignature(RS)]
[numthreads(64, 1, 1)]
void CSMain(uint3 gid : SV_GroupID, uint3 lid : SV_GroupThreadID) {
    float4 rect = asfloat(jobs.Load4(gid.x * 32 + 0));
    uint4 range = jobs.Load4(gid.x * 32 + 16);
    float2 scale = rect.zw;
    for (uint k = lid.x; k < range.y; k += 64) {
        uint src = (range.x + k) * 48;
        float2 p0 = asfloat(outlines.Load2(src + 0)) * scale;
        float2 p1 = asfloat(outlines.Load2(src + 8)) * scale;
        float2 p2 = asfloat(outlines.Load2(src + 16)) * scale;
        float2 p3 = asfloat(outlines.Load2(src + 24)) * scale;
        uint degree = outlines.Load(src + 32);
        float2 a = float2(0, 0), b = float2(0, 0), d = p1 - p0;
        float2 lo = min(p0, p1), hi = max(p0, p1);
        if (degree >= 2) { b = p0 - 2 * p1 + p2; d = 2 * (p1 - p0); lo = min(lo, p2); hi = max(hi, p2); }
        if (degree == 3) { a = -p0 + 3 * p1 - 3 * p2 + p3; b = 3 * (p0 - 2 * p1 + p2); d = 3 * (p1 - p0); lo = min(lo, p3); hi = max(hi, p3); }
        uint dst = (range.z + k) * 64;
        prepared.Store4(dst + 0, asuint(float4(p0.x, d.x, b.x, a.x)));
        prepared.Store4(dst + 16, asuint(float4(p0.y, d.y, b.y, a.y)));
        prepared.Store4(dst + 32, asuint(float4(lo, hi)));
        prepared.Store4(dst + 48, uint4(degree, 0, 0, 0));
    }
}