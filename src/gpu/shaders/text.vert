#version 450
// Analytic-glyph vertex stage. See quad.vert for the pixel→NDC transform and
// for why the sRGB EOTF is applied here rather than per fragment. The glyph
// job table is reached by device address from the shared push-constant block
// (offset 40) — this pipeline binds no descriptor set.
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_buffer_reference2 : require
layout(location=0) in vec2 a_pos;
layout(location=1) in vec2 a_uv;
layout(location=2) in vec4 a_color;
struct Job { vec4 rect; uvec4 range; };
layout(buffer_reference,std430,buffer_reference_align=16) readonly buffer JobTable { Job items[]; };
layout(push_constant) uniform PC {
    vec4 u_screen;
    vec4 u_output;
    layout(offset=40) JobTable jobs;
} pc;
layout(location=0) out vec2 v_position;
layout(location=1) out vec4 v_color;
layout(location=2) flat out uvec2 v_range;
vec3 srgbToLinear(vec3 s) {
    return mix(s/12.92,pow((s+0.055)/1.055,vec3(2.4)),step(vec3(0.04045),s));
}
void main() {
    Job j=pc.jobs.items[uint(a_uv.x)];
    uint corner=uint(gl_VertexIndex)&3u;
    vec2 side=vec2((corner==1u||corner==2u)?1:-1,corner>=2u?1:-1);
    vec2 pos=a_pos+side;
    v_position=pos-j.rect.xy;
    v_range=j.range.zy;
    v_color=vec4(srgbToLinear(a_color.rgb)*pc.u_output.x,a_color.a);
    gl_Position=vec4(pos*pc.u_screen.xy+pc.u_screen.zw,0,1);
}
