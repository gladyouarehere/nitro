#version 450

// quad_text.frag — glyph quads sampling the single-channel R8 coverage atlas
// (src/text atlas baker output). The atlas stores glyph coverage, so the
// sample's red channel IS the alpha: premultiply it into the vertex color's
// alpha channel. RGB passes through untouched (gamma-agnostic v1: the
// swapchain format is non-SRGB — see vulkan.zig pickSurfaceFormat).

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec4 v_color;

layout(set = 0, binding = 0) uniform sampler2D u_atlas;

layout(location = 0) out vec4 o_color;

void main() {
    float coverage = texture(u_atlas, v_uv).r;
    o_color = v_color * vec4(1.0, 1.0, 1.0, coverage);
}
