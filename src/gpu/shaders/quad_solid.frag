#version 450

// quad_solid.frag — solid-color quads (cursor, selection, panel fills).
// UV is ignored; every quad is a flat v_color rectangle.
//
// v_color is LINEAR light (quad.vert applied the sRGB EOTF). ENCODE selects
// how it reaches the attachment; see quad_text.frag for the full contract.

layout(constant_id = 0) const int ENCODE = 0;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec4 v_color;

layout(location = 0) out vec4 o_color;

vec3 linearToSrgb(vec3 l) {
    l = clamp(l, 0.0, 1.0);
    return mix(l * 12.92, 1.055 * pow(l, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), l));
}

vec3 encodeOutput(vec3 l) {
    return ENCODE == 1 ? linearToSrgb(l) : l;
}

void main() {
    o_color = vec4(encodeOutput(v_color.rgb), v_color.a);
}
