#version 450

// quad_solid.frag — solid-color quads (cursor, selection, panel fills).
// UV is ignored; every quad is a flat v_color rectangle.

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec4 v_color;

layout(location = 0) out vec4 o_color;

void main() {
    o_color = v_color;
}
