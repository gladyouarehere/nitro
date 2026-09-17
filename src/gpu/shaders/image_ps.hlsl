// Document pixels are packed sRGB RGBA8 in a backend-owned raw buffer.
#define RS "RootConstants(num32BitConstants=14, b0), SRV(t0), SRV(t1), SRV(t2), SRV(t3)"
#ifndef SRGB_ENCODE
#define SRGB_ENCODE 0
#endif
cbuffer PC : register(b0) { float4 screen; float4 output_scale; };
ByteAddressBuffer pixels : register(t3);
struct PSIn { float2 uv : TEXCOORD0; float4 color : COLOR0; };
float3 srgbToLinear(float3 s) { return lerp(s/12.92,pow((s+0.055)/1.055,2.4),step(0.04045,s)); }
float3 encoded(float3 l) { return lerp(l*12.92,1.055*pow(l,1.0/2.4)-0.055,step(0.0031308,l)); }
float3 pixel(int2 p, int2 dims) {
    p=clamp(p,int2(0,0),dims-1);
    uint v=pixels.Load(8+4*(p.y*dims.x+p.x));
    return srgbToLinear(float3(v&255,(v>>8)&255,(v>>16)&255)/255.0);
}
[RootSignature(RS)]
float4 PSMain(PSIn i) : SV_Target0 {
    int2 dims=int2(pixels.Load(0),pixels.Load(4));
    float2 p=i.uv*dims-0.5; int2 q=int2(floor(p)); float2 f=frac(p);
    float3 rgb=lerp(lerp(pixel(q,dims),pixel(q+int2(1,0),dims),f.x),lerp(pixel(q+int2(0,1),dims),pixel(q+int2(1,1),dims),f.x),f.y)*output_scale.x;
    return float4(SRGB_ENCODE==1 ? encoded(rgb) : rgb,1);
}
