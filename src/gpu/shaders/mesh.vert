#version 450
// mesh.vert — depth-tested 3D pass. There is no vertex input state: the mesh
// table's device address arrives in this pass's push constants and vertices
// are pulled by gl_VertexIndex (the index buffer still feeds the index, so
// vertex reuse is the hardware's as usual).
//
// Faces are flat — one normal and one colour per face — so lighting is exact
// at the vertices and interpolation adds nothing. Doing it here rather than
// per fragment also keeps the sRGB EOTF off the fragment path, exactly as
// quad.vert does for the 2D pipelines. Everything downstream is LINEAR light.
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_buffer_reference2 : require
struct MeshVertex { float px; float py; float pz; uint normal; uint color; };
layout(buffer_reference,std430,buffer_reference_align=4) readonly buffer VertexTable { MeshVertex items[]; };
layout(push_constant) uniform PC {
    mat4 u_view_projection;
    // x: linear luminance scale (1.0 in SDR). yzw: world-space light direction.
    vec4 u_params;
    VertexTable vertices;
} pc;
layout(location=0) out vec4 v_color;
vec3 srgbToLinear(vec3 s) {
    return mix(s/12.92,pow((s+0.055)/1.055,vec3(2.4)),step(vec3(0.04045),s));
}
void main() {
    MeshVertex v = pc.vertices.items[gl_VertexIndex];
    vec3 normal = normalize(unpackSnorm4x8(v.normal).xyz);
    vec4 color = unpackUnorm4x8(v.color);
    float lambert = max(dot(normal, normalize(pc.u_params.yzw)), 0.0);
    // Ambient floor so an unlit face is readable rather than black.
    float shade = 0.30 + 0.70 * lambert;
    v_color = vec4(srgbToLinear(color.rgb) * shade * pc.u_params.x, color.a);
    gl_Position = pc.u_view_projection * vec4(v.px, v.py, v.pz, 1.0);
}
