
struct Quad {
    vec4 bounds;
    vec4 fill;
    vec4 border_color;
    vec4 corners;
    vec4 border_widths;
    vec2 offset;
    float blur;
    float pad;
};

struct Sprite {
    vec4 bounds;
    vec4 uv;
    vec4 tint;
    vec4 secondary;
    vec4 corners;
    float grayscale;
    float opacity;
    float pad0;
    float pad1;
};

struct Mesh {
    vec4 fill;
    uint first;
    uint count;
    float width;
    uint edge_first;
};

layout(std430, set = 0, binding = 0) readonly buffer Quads { Quad quads[]; };
layout(std430, set = 0, binding = 1) readonly buffer Sprites { Sprite sprites[]; };
layout(std430, set = 0, binding = 2) readonly buffer Meshes { Mesh meshes[]; };
layout(std430, set = 0, binding = 3) readonly buffer MeshPoints { vec2 mesh_points[]; };
layout(std430, set = 0, binding = 4) readonly buffer EdgeModes { uint triangle_edge_modes[]; };
layout(set = 0, binding = 5) uniform Viewport { vec2 size; } viewport;
// vk_types.PushConstants. A primitive's sequence number is its position in paint order
// across the frame: an instance's is its index plus seq_offset, and a triangle mesh is an
// instance indexed by its mesh index. A strip's or point cloud's is draw.mesh plus
// seq_offset. The opaque prepass reads instance reverse_sum - index, so it walks a draw
// front to back.
layout(push_constant) uniform Draw {
    uint mesh;
    int seq_offset;
    uint seq_total;
    uint reverse_sum;
    float depth_scale;
} draw;

vec2 unit_vertex(uint vertex) {
    const vec2 corners[6] = vec2[6](
        vec2(0, 0), vec2(1, 0), vec2(0, 1),
        vec2(1, 0), vec2(1, 1), vec2(0, 1));
    return corners[vertex];
}

// Depth of sequence number seq in (0, 1); later primitives get smaller depths. The
// prepass and the main pass evaluate this same product of exact integers and the CPU's
// depth_scale (1 / (seq_total + 1)). Vulkan rounds a multiply correctly, so a primitive
// gets bit-identical depths in both passes and the main pass's strict less test skips
// exactly the pixels the prepass painted or a later opaque interior hides.
float order_depth(uint seq) {
    return float(draw.seq_total - seq) * draw.depth_scale;
}

float instance_depth(uint index) {
    return order_depth(uint(int(index) + draw.seq_offset));
}

float mesh_depth() {
    return order_depth(uint(int(draw.mesh) + draw.seq_offset));
}

vec4 clip_position(vec2 position, float depth) {
    return vec4(position / viewport.size * 2.0 - 1.0, depth, 1.0);
}
