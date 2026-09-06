#version 450
layout(location=0) in vec2 a_pos;
layout(location=1) in vec2 a_uv;
layout(location=2) in vec4 a_color;
layout(push_constant) uniform PC { vec4 u_screen; } pc;
struct Job { vec4 rect; uvec4 range; };
layout(std430,set=0,binding=1) readonly buffer Jobs { Job jobs[]; };
layout(location=0) out vec2 v_position;
layout(location=1) out vec4 v_color;
layout(location=2) flat out uvec2 v_range;
void main() {
    Job j=jobs[uint(a_uv.x)];
    uint corner=uint(gl_VertexIndex)&3u;
    vec2 side=vec2((corner==1u||corner==2u)?1:-1,corner>=2u?1:-1);
    vec2 pos=a_pos+side;
    v_position=pos-j.rect.xy;
    v_range=j.range.zy;
    v_color=a_color;
    gl_Position=vec4(pos*pc.u_screen.xy+pc.u_screen.zw,0,1);
}
