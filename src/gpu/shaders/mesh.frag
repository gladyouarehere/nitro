#version 450
// mesh.frag — the 3D pass's counterpart to quad_solid.frag. v_color is LINEAR
// light and already shaded; ENCODE selects how it reaches the attachment and
// must match the 2D pipelines, or a fallback UNORM swapchain would show the
// 3D pass in a different colour space from the UI drawn over it.
layout(constant_id=0) const int ENCODE = 0;
layout(location=0) in vec4 v_color;
layout(location=0) out vec4 o_color;
vec3 linearToSrgb(vec3 l) {
    l=clamp(l,0.0,1.0);
    return mix(l*12.92,1.055*pow(l,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),l));
}
void main() {
    o_color = vec4(ENCODE==1?linearToSrgb(v_color.rgb):v_color.rgb, v_color.a);
}
