#version 450
// Exact signed box-filter area of Bezier outlines. No texture, distance field,
// flattening tolerance, or fixed-resolution representation is involved.
//
// v_color arrives as LINEAR light (text.vert applied the sRGB EOTF), and the
// analytic coverage is a true geometric area, so the alpha blend the hardware
// performs is a physically correct linear-light composite. ENCODE says how
// linear light reaches the attachment:
//   0 (passthrough) — the attachment encodes for us: an `_SRGB` format applies
//       the sRGB OETF in hardware, and an scRGB float attachment stores linear
//       light directly. Hardware blending happens in linear light either way.
//   1 (srgb_encode) — legacy UNORM + SRGB_NONLINEAR attachment with no
//       hardware transfer function. The OETF is applied here, so blending
//       happens in encoded space exactly as it did before HDR support landed.
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_buffer_reference2 : require
layout(constant_id=0) const int ENCODE = 0;
layout(location=0) in vec2 v_position;
layout(location=1) in vec4 v_color;
layout(location=2) flat in uvec2 v_range;
struct Prepared { vec4 x; vec4 y; vec4 bounds; uvec4 meta; };
layout(buffer_reference,std430,buffer_reference_align=16) readonly buffer PreparedIn { Prepared items[]; };
// The prepared-curve table arrives as a device address in the shared push-
// constant block (offset 48); this pipeline binds no descriptor set.
// u_output.y is the coverage sharpening dial (see `sharpen`); .x is the
// luminance scale the vertex stage already applied to the colour.
layout(push_constant) uniform PC {
    layout(offset=16) vec4 u_output;
    layout(offset=48) PreparedIn prepared;
} pc;
layout(location=0) out vec4 o_color;
float value(vec4 p,float t) { return ((p.w*t+p.z)*t+p.y)*t+p.x; }
float cubeRoot(float x) { return sign(x)*pow(abs(x),1.0/3.0); }
int roots(vec4 p,out vec3 r) {
    float scale=max(max(abs(p.y),abs(p.z)),abs(p.w));
    if(abs(p.w)<=scale*1e-6) {
        if(abs(p.z)<=scale*1e-6) { if(abs(p.y)<1e-12)return 0; r.x=-p.x/p.y;return 1; }
        float d=p.y*p.y-4*p.z*p.x;
        if(d<0)return 0;
        float q=-0.5*(p.y+(p.y>=0?1:-1)*sqrt(d));
        if(abs(q)<1e-12) { r.x=-p.y/(2*p.z);return 1; }
        r.xy=vec2(q/p.z,p.x/q);return 2;
    }
    vec3 a=p.xyz/p.w;
    float q=(3*a.y-a.z*a.z)/9;
    float s=(9*a.z*a.y-27*a.x-2*a.z*a.z*a.z)/54;
    float d=q*q*q+s*s;
    if(d>=0) { r.x=cubeRoot(s+sqrt(d))+cubeRoot(s-sqrt(d))-a.z/3;return 1; }
    float theta=acos(clamp(s/sqrt(-q*q*q),-1,1));
    r=2*sqrt(-q)*cos((vec3(theta)+vec3(0,6.28318530718,12.56637061436))/3)-a.z/3;
    return 3;
}
vec4 interval(vec4 p,float a,float h) {
    return vec4(value(p,a),(p.y+2*p.z*a+3*p.w*a*a)*h,(p.z+3*p.w*a)*h*h,p.w*h*h*h);
}
float integrate(vec4 x,vec4 y,float a,float b) {
    // Change variable before integrating, avoiding subtraction of two large
    // antiderivatives when zoom makes the contributing interval very short.
    x=interval(x,a,b-a);y=interval(y,a,b-a);
    return x.x*y.y+(2*x.x*y.z+x.y*y.y)/2+
        (3*x.x*y.w+2*x.y*y.z+x.z*y.y)/3+
        (3*x.y*y.w+2*x.z*y.z+x.w*y.y)/4+
        (3*x.z*y.w+2*x.w*y.z)/5+x.w*y.w/2;
}
float area(Prepared c,vec2 origin) {
    if(c.bounds.w<=origin.y||c.bounds.y>=origin.y+1||c.bounds.z<=origin.x)return 0;
    vec4 x=c.x,y=c.y;x.x-=origin.x;y.x-=origin.y;
    float cuts[14];cuts[0]=0;cuts[1]=1;int n=2;vec3 r;
    for(int edge=0;edge<4;edge++) {
        // Curves wholly right of this pixel contribute a clipped dy, so
        // their x roots cannot affect the integral.
        if(edge>=2&&c.bounds.x>=origin.x+1)break;
        vec4 p=edge<2?y:x;p.x-=float(edge&1);
        int count=roots(p,r);
        for(int k=0;k<count;k++)if(r[k]>0&&r[k]<1)cuts[n++]=r[k];
    }
    for(int i=1;i<n;i++) { float t=cuts[i];int j=i;while(j>0&&cuts[j-1]>t){cuts[j]=cuts[j-1];j--;}cuts[j]=t; }
    float sum=0;
    for(int i=1;i<n;i++) {
        float a=cuts[i-1],b=cuts[i],mid=(a+b)*0.5;
        float ym=value(y,mid);if(ym<=0||ym>=1)continue;
        float xm=value(x,mid);if(xm<=0)continue;
        sum+=xm>=1?value(y,b)-value(y,a):integrate(x,y,a,b);
    }
    return sum;
}
vec3 linearToSrgb(vec3 l) {
    l=clamp(l,0.0,1.0);
    return mix(l*12.92,1.055*pow(l,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),l));
}
vec3 encodeOutput(vec3 l) { return ENCODE==1?linearToSrgb(l):l; }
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
    return mix(a, s, k);
}
void main() {
    float coverage=0;vec2 origin=v_position-vec2(0.5);
    for(uint i=0;i<v_range.y;i++)coverage+=area(pc.prepared.items[v_range.x+i],origin);
    float alpha = sharpen(clamp(abs(coverage), 0.0, 1.0), pc.u_output.y);
    o_color=vec4(encodeOutput(v_color.rgb),v_color.a*alpha);
}
