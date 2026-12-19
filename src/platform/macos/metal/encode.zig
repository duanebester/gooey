const std = @import("std");
const assert = std.debug.assert;

const objc = @import("objc");
const mtl = @import("api.zig");
const shaders = @import("shaders.zig");
const pipelines_mod = @import("pipelines.zig");
const packed_frame = @import("../../../core/packed_frame.zig");
const texture_planes = @import("texture_planes.zig");

const PackedFrame = packed_frame.PackedFrame;
const Pipeline = packed_frame.Pipeline;

pub const Targets = struct {
    pipelines: *const pipelines_mod.Pipelines,
    planes: *texture_planes.TexturePlanes,
    row: u32,
};

/// Encodes the frame in two passes over its draws. The opaque prepass walks quad draws
/// back to front in reverse and paints each opaque interior with its paint-order depth;
/// the main pass then draws every primitive in paint order with a strict less depth test,
/// so pixels a later opaque interior covers are never shaded twice.
pub fn encodeDraws(encoder: objc.Object, frame: *const PackedFrame, targets: Targets) void {
    assert(frame.clip_count >= 1);
    assert(frame.draw_count <= frame.draws.len);
    const seq_total = sequenceTotal(frame);
    encodeOpaquePrepass(encoder, frame, targets.pipelines, seq_total);
    encodeMainPass(encoder, frame, targets, seq_total);
}

/// One sequence number per instanced primitive and per mesh, in paint order.
fn sequenceTotal(frame: *const PackedFrame) u32 {
    var total: u32 = 0;
    for (frame.drawList()) |*draw| {
        assert(draw.count > 0);
        total += draw.count;
    }
    assert(total <= frame.quad_count + frame.sprite_count + frame.mesh_count +
        frame.custom_count + frame.texture_count);
    return total;
}

fn encodeOpaquePrepass(
    encoder: objc.Object,
    frame: *const PackedFrame,
    pipelines: *const pipelines_mod.Pipelines,
    seq_total: u32,
) void {
    assert(seq_total < (1 << 24)); // Exact in the f32 depth expression.
    encoder.msgSend(void, "setRenderPipelineState:", .{pipelines.opaque_state.value});
    encoder.msgSend(void, "setDepthStencilState:", .{pipelines.depth_prepass.value});
    var seq_end: u32 = seq_total;
    var index: u32 = frame.draw_count;
    while (index > 0) {
        index -= 1;
        const draw = &frame.draws[index];
        assert(seq_end >= draw.count);
        seq_end -= draw.count;
        if (draw.pipeline != .quad) continue;
        setDrawBytes(encoder, frame, draw, .{
            .seq_offset = @as(i32, @intCast(seq_end)) - @as(i32, @intCast(draw.first)),
            .seq_total = seq_total,
            .reverse_sum = 2 * draw.first + draw.count - 1,
        });
        drawInstances(encoder, draw);
    }
    assert(seq_end == 0);
}

fn encodeMainPass(
    encoder: objc.Object,
    frame: *const PackedFrame,
    targets: Targets,
    seq_total: u32,
) void {
    const pipelines = targets.pipelines;
    encoder.msgSend(void, "setDepthStencilState:", .{pipelines.depth_main.value});
    var bound: ?Bound = null;
    var seq: u32 = 0;
    for (frame.drawList()) |*draw| {
        assert(draw.clip < frame.clip_count);
        assert(frame.clips[draw.clip][2] > 0);
        assert(frame.clips[draw.clip][3] > 0);
        const wanted = Bound{ .pipeline = draw.pipeline, .shader = draw.shader };
        if (bound == null or !std.meta.eql(bound.?, wanted)) {
            encoder.msgSend(void, "setRenderPipelineState:", .{
                pipelines.state(draw.pipeline, draw.shader).value,
            });
            bound = wanted;
        }
        setBytes(encoder, "setFragmentBytes:length:atIndex:", .{
            .bytes = std.mem.asBytes(&frame.clips[draw.clip]),
            .index = shaders.fragment_buffer_clip,
        });
        const base_instance = if (draw.pipeline.kind() == .mesh) 0 else draw.first;
        const order: shaders.DrawOrder = .{
            .seq_offset = @as(i32, @intCast(seq)) - @as(i32, @intCast(base_instance)),
            .seq_total = seq_total,
            .reverse_sum = 0,
        };
        setDrawBytes(encoder, frame, draw, order);
        switch (draw.pipeline.kind()) {
            .quad, .sprite, .custom => drawInstances(encoder, draw),
            .texture => if (targets.planes.bind(encoder, draw.shader, targets.row)) {
                drawInstances(encoder, draw);
            },
            .mesh => draw_meshes(encoder, draw.pipeline, frame.drawRange(draw, .mesh), order),
        }
        seq += draw.count;
    }
    assert(seq == seq_total);
}

fn setDrawBytes(
    encoder: objc.Object,
    frame: *const PackedFrame,
    draw: *const packed_frame.Draw,
    order: shaders.DrawOrder,
) void {
    assert(draw.clip < frame.clip_count);
    assert(order.seq_total > 0);
    setBytes(encoder, "setVertexBytes:length:atIndex:", .{
        .bytes = std.mem.asBytes(&frame.clips[draw.clip]),
        .index = shaders.buffer_vertex_clip,
    });
    setBytes(encoder, "setVertexBytes:length:atIndex:", .{
        .bytes = std.mem.asBytes(&order),
        .index = shaders.buffer_order,
    });
}

const Bound = struct { pipeline: Pipeline, shader: u8 };

fn drawInstances(encoder: objc.Object, draw: *const packed_frame.Draw) void {
    assert(draw.count > 0);
    assert(draw.pipeline.kind() != .mesh);
    encoder.msgSend(void, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", .{
        @backingInt(mtl.MTLPrimitiveType.triangle),
        @as(c_ulong, 0),
        @as(c_ulong, shaders.instance_vertex_count),
        @as(c_ulong, draw.count),
        @as(c_ulong, draw.first),
    });
}

const inline_bytes_max = 4096;
const Mesh = packed_frame.Mesh;

/// Each mesh contributes 32 inline bytes once. Equal vertex counts let consecutive
/// triangle meshes share a draw without padding or reordering. A strip or point cloud
/// already uses the instance index for its own segments or points.
fn draw_meshes(
    encoder: objc.Object,
    pipeline: Pipeline,
    meshes: []const Mesh,
    first_order: shaders.DrawOrder,
) void {
    assert(meshes.len > 0);
    assert(pipeline.kind() == .mesh);
    var order = first_order;
    var remaining = meshes;
    while (remaining.len > 0) {
        const count = if (pipeline == .triangles) triangle_batch_count(remaining) else 1;
        draw_mesh_batch(encoder, pipeline, remaining[0..count]);
        remaining = remaining[count..];
        if (remaining.len == 0) break;
        order.seq_offset += @intCast(count);
        assert(order.seq_offset < order.seq_total);
        setBytes(encoder, "setVertexBytes:length:atIndex:", .{
            .bytes = std.mem.asBytes(&order),
            .index = shaders.buffer_order,
        });
    }
}

fn triangle_batch_count(meshes: []const Mesh) usize {
    assert(meshes.len > 0);
    assert(meshes[0].count % 3 == 0);
    const limit = @min(meshes.len, @divExact(inline_bytes_max, @sizeOf(Mesh)));
    var count: usize = 1;
    while (count < limit and meshes[count].count == meshes[0].count) count += 1;
    return count;
}

test "triangle instances stop at a different vertex count or the inline byte limit" {
    var meshes: [129]Mesh = undefined;
    for (&meshes) |*mesh| mesh.count = 6;
    try std.testing.expectEqual(128, triangle_batch_count(meshes[0..128]));
    try std.testing.expectEqual(128, triangle_batch_count(&meshes));
    try std.testing.expectEqual(1, triangle_batch_count(meshes[128..]));
    meshes[12].count = 3;
    try std.testing.expectEqual(12, triangle_batch_count(&meshes));
    try std.testing.expectEqual(1, triangle_batch_count(meshes[12..]));
}

fn draw_mesh_batch(encoder: objc.Object, pipeline: Pipeline, meshes: []const Mesh) void {
    const mesh = &meshes[0];
    assert(mesh.count > 0);
    if (pipeline != .triangles) assert(meshes.len == 1);
    setBytes(encoder, "setVertexBytes:length:atIndex:", .{
        .bytes = std.mem.sliceAsBytes(meshes),
        .index = shaders.buffer_mesh,
    });
    const vertex_count: u64, const instance_count: u64 =
        switch (pipeline) {
            .triangles => .{
                @as(u64, @divExact(mesh.count, 3)) * shaders.triangle_draw_vertex_count,
                meshes.len,
            },
            .strip_expanded => .{ shaders.instance_vertex_count, mesh.count - 1 },
            .point_instanced => .{ shaders.instance_vertex_count, mesh.count },
            .quad, .glyph, .svg, .image, .texture, .custom => unreachable,
        };
    assert(instance_count > 0);
    encoder.msgSend(void, "drawPrimitives:vertexStart:vertexCount:instanceCount:", .{
        @backingInt(mtl.MTLPrimitiveType.triangle),
        @as(c_ulong, 0),
        @as(c_ulong, vertex_count),
        @as(c_ulong, instance_count),
    });
}

fn setBytes(
    encoder: objc.Object,
    comptime selector: [:0]const u8,
    options: struct { bytes: []const u8, index: u32 },
) void {
    assert(options.bytes.len > 0);
    assert(options.bytes.len <= inline_bytes_max);
    encoder.msgSend(void, selector, .{
        @as(*const anyopaque, @ptrCast(options.bytes.ptr)),
        @as(c_ulong, options.bytes.len),
        @as(c_ulong, options.index),
    });
}

pub fn bindFrame(encoder: objc.Object, bindings: struct {
    quads: objc.Object,
    sprites: objc.Object,
    points: objc.Object,
    edge_modes: objc.Object,
    customs: objc.Object,
    texture_draws: ?objc.Object,
    params: objc.Object,
    shade_frame: shaders.ShadeFrame,
    textures: [3]objc.Object,
    viewport_logical: [2]f32,
}) void {
    assert(bindings.viewport_logical[0] > 0);
    assert(bindings.viewport_logical[1] > 0);
    const buffers = [_]struct { objc.Object, u32 }{
        .{ bindings.quads, shaders.buffer_quads },
        .{ bindings.sprites, shaders.buffer_sprites },
        .{ bindings.points, shaders.buffer_points },
        .{ bindings.edge_modes, shaders.buffer_edge_modes },
        .{ bindings.customs, shaders.buffer_customs },
    };
    for (buffers) |entry| {
        encoder.msgSend(void, "setVertexBuffer:offset:atIndex:", .{
            entry[0].value,
            @as(c_ulong, 0),
            @as(c_ulong, entry[1]),
        });
    }
    if (bindings.texture_draws) |texture_draws| {
        encoder.msgSend(void, "setVertexBuffer:offset:atIndex:", .{
            texture_draws.value,
            @as(c_ulong, 0),
            @as(c_ulong, shaders.buffer_textures),
        });
    }
    setBytes(encoder, "setVertexBytes:length:atIndex:", .{
        .bytes = std.mem.asBytes(&bindings.viewport_logical),
        .index = shaders.buffer_viewport,
    });
    encoder.msgSend(void, "setFragmentBuffer:offset:atIndex:", .{
        bindings.params.value,
        @as(c_ulong, 0),
        @as(c_ulong, shaders.fragment_buffer_params),
    });
    setBytes(encoder, "setFragmentBytes:length:atIndex:", .{
        .bytes = std.mem.asBytes(&bindings.shade_frame),
        .index = shaders.fragment_buffer_shade_frame,
    });
    const texture_indices = [3]u32{
        shaders.texture_glyph,
        shaders.texture_svg,
        shaders.texture_image,
    };
    for (bindings.textures, texture_indices) |texture, index| {
        encoder.msgSend(void, "setFragmentTexture:atIndex:", .{
            texture.value,
            @as(c_ulong, index),
        });
    }
}
