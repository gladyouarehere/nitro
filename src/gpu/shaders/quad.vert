#version 450

// quad.vert — shared vertex shader for both nitro quads pipelines (solid, text).
//
// Vertices arrive in y-down pixel coordinates (see src/ui/batcher.zig Vertex).
// With Vulkan's standard positive-height viewport, NDC y=-1 is framebuffer
// top and y=+1 is bottom. The push constant therefore maps y-down pixels
// directly: u_screen = (2/width, 2/height, -1, -1), so
//   gl_Position = vec4(a_pos * u_screen.xy + u_screen.zw, 0.0, 1.0)
// maps (0,0) → (-1,-1) top-left and (w,h) → (+1,+1) bottom-right.
// Scissor rectangles use the same y-down framebuffer coordinates.
//
// Color: a_color arrives sRGB-ENCODED (the u8 UI colors authored in
// src/editor). Everything downstream of here is LINEAR light, so the sRGB
// EOTF is applied once per vertex — quad colors are flat, so this is four
// evaluations per quad instead of one per covered fragment. u_output.x is
// the linear scale that places SDR white at the negotiated display level
// (1.0 in SDR; sdr_white_nits/80 on an scRGB HDR swapchain, where values
// above 1.0 are legal signal above the scRGB SDR reference).

layout(location = 0) in vec2 a_pos;
layout(location = 1) in vec2 a_uv;
layout(location = 2) in vec4 a_color;

layout(push_constant) uniform PC {
    vec4 u_screen;
    vec4 u_output;
} pc;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec4 v_color;

// sRGB EOTF (IEC 61966-2-1), exact — not the 2.2 power approximation.
vec3 srgbToLinear(vec3 s) {
    return mix(s / 12.92, pow((s + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), s));
}

void main() {
    v_uv = a_uv;
    // Alpha is a coverage/opacity fraction, never gamma-encoded: it stays as is.
    v_color = vec4(srgbToLinear(a_color.rgb) * pc.u_output.x, a_color.a);
    gl_Position = vec4(a_pos * pc.u_screen.xy + pc.u_screen.zw, 0.0, 1.0);
}
