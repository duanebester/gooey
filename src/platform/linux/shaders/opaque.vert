#version 450
#extension GL_GOOGLE_include_directive : require
#include "packed.glsl"

layout(location = 0) flat out vec4 out_color;

// Opaque prepass, drawn front to back before everything else: each quad whose fill is
// fully opaque paints the part of its interior where unified.frag would output exactly
// its fill, and writes its depth. The interior insets every side by that side's border,
// the largest corner radius and one logical pixel, so the outer and inner distances are
// at most -1 there and both coverages are 1. Other quads collapse to a point. The draw's
// scissor clips this pass exactly as it clips the main pass.
void main() {
    uint vid = uint(gl_VertexIndex) % 6u;
    uint index = draw.reverse_sum - uint(gl_VertexIndex) / 6u;
    Quad q = quads[index];
    vec4 r = q.corners;
    float radius = max(max(r.x, r.y), max(r.z, r.w));
    vec4 bw = q.border_widths;
    vec2 inner_min = q.bounds.xy + vec2(bw.w, bw.x) + radius + 1.0;
    vec2 inner_max = q.bounds.xy + q.bounds.zw - vec2(bw.y, bw.z) - radius - 1.0;
    bool opaque = q.blur <= 0.0 && q.fill.a >= 1.0 &&
        inner_min.x < inner_max.x && inner_min.y < inner_max.y;
    vec2 pos = mix(inner_min, inner_max, unit_vertex(vid));
    gl_Position = opaque ? clip_position(pos, instance_depth(index)) : vec4(0.0, 0.0, 0.0, 1.0);
    out_color = q.fill;
}
