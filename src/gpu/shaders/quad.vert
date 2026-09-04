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

layout(location = 0) in vec2 a_pos;
layout(location = 1) in vec2 a_uv;
layout(location = 2) in vec4 a_color;

layout(push_constant) uniform PC {
    vec4 u_screen;
} pc;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec4 v_color;

void main() {
    v_uv = a_uv;
    v_color = a_color;
    gl_Position = vec4(a_pos * pc.u_screen.xy + pc.u_screen.zw, 0.0, 1.0);
}
