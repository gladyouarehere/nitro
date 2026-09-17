#version 450
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require
layout(constant_id = 0) const int ENCODE = 0;
layout(buffer_reference, std430, buffer_reference_align = 4) readonly buffer Pixels { uint data[]; };
layout(push_constant) uniform PC {
    vec4 screen; vec4 u_output;
    layout(offset = 56) Pixels pixels;
} pc;
layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec4 v_color;
layout(location = 0) out vec4 o_color;
vec3 linear(vec3 s) { return mix(s/12.92, pow((s+0.055)/1.055,vec3(2.4)),step(vec3(0.04045),s)); }
vec3 encoded(vec3 l) { return mix(l*12.92,1.055*pow(l,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),l)); }
vec3 samplePixel(ivec2 p, ivec2 dims) {
    p = clamp(p,ivec2(0),dims-1);
    return linear(unpackUnorm4x8(pc.pixels.data[2+p.y*dims.x+p.x]).rgb);
}
void main() {
    ivec2 dims = ivec2(pc.pixels.data[0],pc.pixels.data[1]);
    vec2 p = v_uv*vec2(dims)-0.5;
    ivec2 q = ivec2(floor(p)); vec2 f=fract(p);
    vec3 rgb=mix(mix(samplePixel(q,dims),samplePixel(q+ivec2(1,0),dims),f.x),
                 mix(samplePixel(q+ivec2(0,1),dims),samplePixel(q+ivec2(1,1),dims),f.x),f.y)*pc.u_output.x;
    o_color=vec4(ENCODE==1 ? encoded(rgb) : rgb, 1);
}
