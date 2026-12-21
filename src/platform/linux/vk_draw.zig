const std = @import("std");
const vk = @import("vulkan.zig");
const vk_types = @import("vk_types.zig");
const packed_mod = @import("../../core/packed_frame.zig");
const mesh_edges = @import("../mesh_edges.zig");
const scissor_rule = @import("../scissor.zig");
const limits_mod = @import("../../core/limits.zig");

const assert = std.debug.assert;

const PackedFrame = packed_mod.PackedFrame;
const Pipeline = packed_mod.Pipeline;
const FrameBuffer = vk_types.FrameBuffer;
const FrameCapacity = vk_types.FrameCapacity;

pub const pipeline_count: u32 = packed_mod.builtin_pipeline_count;

const instance_vertex_count: u32 = 6;

comptime {
    assert(mesh_edges.triangle_draw_vertex_count == 21);
}

pub const Target = struct {
    command: vk.CommandBuffer,
    layout: vk.PipelineLayout,
    pipelines: *const [pipeline_count]vk.Pipeline,
    opaque_pipeline: vk.Pipeline,
    descriptor_set: vk.DescriptorSet,
    extent: vk.Extent2D,
    /// The render pass's area. Every scissor stays inside it: a partial redraw must not
    /// touch the pixels it keeps.
    area: vk.Rect2D,
    scale_x: f32,
    scale_y: f32,
};

pub fn writeInstances(
    frame: *const PackedFrame,
    mapped: *const [vk_types.frame_buffer_count][*]u8,
    capacity: *const FrameCapacity,
) void {
    const counts = FrameCapacity.usedCounts(frame);
    const sources = [vk_types.frame_buffer_count][]const u8{
        std.mem.sliceAsBytes(frame.quadList()),
        std.mem.sliceAsBytes(frame.spriteList()),
        std.mem.sliceAsBytes(frame.meshList()),
        std.mem.sliceAsBytes(frame.mesh_points),
        std.mem.sliceAsBytes(frame.edgeModeList()),
    };
    for (std.enums.values(FrameBuffer), counts, sources) |buffer, count, source| {
        const count_max = capacity.countMax(buffer);
        if (count > count_max) {
            std.debug.panic("Vulkan frame buffer '{t}' cannot hold frame {d}: capacity {d}, " ++
                "{d} requested. The packed frame and the renderer must share one budget.", .{
                buffer,
                frame.frame_number,
                count_max,
                count,
            });
        }
        assert(source.len == @as(u64, count) * FrameCapacity.elementBytes(buffer));
        @memcpy(mapped[@backingInt(buffer)][0..source.len], source);
    }
}

/// Records the frame in two passes over its draws. The opaque prepass walks quad draws
/// back to front in reverse and paints each opaque interior with its paint-order depth;
/// the main pass then draws every primitive in paint order with a strict less depth test,
/// so pixels a later opaque interior covers are shaded once. Returns the draw calls.
///
/// Resource sketch: the prepass adds one draw call per quad draw (six vertices per quad,
/// zero-area for quads with no opaque interior) and one push constant per draw. Its
/// interiors cost one flat-colour fragment per covered pixel and then early depth tests
/// reject every later-in-order fragment beneath them in both passes.
pub fn recordDraws(target: *const Target, frame: *const PackedFrame) u32 {
    assert(target.command != null);
    assert(target.scale_x > 0);
    assert(target.scale_y > 0);
    vk.vkCmdBindDescriptorSets(
        target.command,
        vk.VK_PIPELINE_BIND_POINT_GRAPHICS,
        target.layout,
        0,
        1,
        (&target.descriptor_set)[0..1],
        0,
        null,
    );
    const order = DrawOrder.of(frame);
    if (order.seq_total == 0) return 0;
    const prepass_calls = recordOpaquePrepass(target, frame, order);
    const main_calls = recordMainPass(target, frame, order);
    return prepass_calls + main_calls;
}

/// The frame's paint-order total and the depth scale both passes share.
const DrawOrder = struct {
    seq_total: u32,
    depth_scale: f32,

    fn of(frame: *const PackedFrame) DrawOrder {
        assert(frame.draw_count <= frame.draws.len);
        var total: u32 = 0;
        for (frame.drawList()) |*draw| {
            assert(draw.count > 0);
            total += draw.count;
        }
        assert(total <= frame.quad_count + frame.sprite_count + frame.mesh_count);
        assert(total < depth_sequence_count_max);
        const scale: f32 = 1.0 / @as(f32, @floatFromInt(total + 1));
        return .{ .seq_total = total, .depth_scale = scale };
    }

    fn constants(self: DrawOrder, options: struct {
        seq: u32,
        first: u32,
        reverse_sum: u32,
    }) vk_types.PushConstants {
        // Both bounds keep the i32 casts below exact: every pool's capacity is checked
        // at comptime to stay under depth_sequence_count_max, far below the i32 range.
        assert(options.seq < self.seq_total);
        assert(options.first < depth_sequence_count_max);
        return .{
            .mesh = 0,
            .seq_offset = @as(i32, @intCast(options.seq)) - @as(i32, @intCast(options.first)),
            .seq_total = self.seq_total,
            .reverse_sum = options.reverse_sum,
            .depth_scale = self.depth_scale,
        };
    }
};

/// Sequence numbers must map to distinct, ordered depths in every depth format the
/// renderer picks: X8_D24 resolves 2^24 steps, and keeping the total under 2^23 leaves
/// two steps between neighbours. f32 depths resolve finer still.
const depth_sequence_count_max: u32 = 1 << 23;

comptime {
    const ceiling = &limits_mod.PaintLimits.ceiling;
    const primitive_count_max = @as(u64, packed_mod.quadCapacity(ceiling)) +
        packed_mod.spriteCapacity(ceiling) + packed_mod.meshCapacity(ceiling);
    assert(primitive_count_max < depth_sequence_count_max);
}

fn recordOpaquePrepass(target: *const Target, frame: *const PackedFrame, order: DrawOrder) u32 {
    assert(target.opaque_pipeline != null);
    vk.vkCmdBindPipeline(
        target.command,
        vk.VK_PIPELINE_BIND_POINT_GRAPHICS,
        target.opaque_pipeline,
    );
    var bound_clip: ?u32 = null;
    var draw_calls: u32 = 0;
    var seq_end: u32 = order.seq_total;
    var index: u32 = frame.draw_count;
    while (index > 0) {
        index -= 1;
        const draw = &frame.draws[index];
        assert(seq_end >= draw.count);
        seq_end -= draw.count;
        if (draw.pipeline != .quad) continue;
        const scissor = scissorRect(frame.clips[draw.clip], target) orelse continue;
        if (bound_clip != draw.clip) {
            vk.vkCmdSetScissor(target.command, 0, 1, (&scissor)[0..1]);
            bound_clip = draw.clip;
        }
        pushConstants(target, &order.constants(.{
            .seq = seq_end,
            .first = draw.first,
            .reverse_sum = 2 * draw.first + draw.count - 1,
        }));
        drawInstances(target, draw);
        draw_calls += 1;
    }
    assert(seq_end == 0);
    return draw_calls;
}

fn recordMainPass(target: *const Target, frame: *const PackedFrame, order: DrawOrder) u32 {
    var bound_pipeline: ?Pipeline = null;
    var bound_clip: ?u32 = null;
    var draw_calls: u32 = 0;
    var seq: u32 = 0;
    for (frame.drawList()) |*draw| {
        assert(draw.clip < frame.clip_count);
        assert(frame.clips[draw.clip][2] > 0);
        assert(frame.clips[draw.clip][3] > 0);
        const draw_seq = seq;
        seq += draw.count;
        const scissor = scissorRect(frame.clips[draw.clip], target) orelse continue;
        if (bound_clip != draw.clip) {
            vk.vkCmdSetScissor(target.command, 0, 1, (&scissor)[0..1]);
            bound_clip = draw.clip;
        }
        if (bound_pipeline != draw.pipeline) {
            const pipeline = target.pipelines[@backingInt(draw.pipeline)];
            assert(pipeline != null);
            vk.vkCmdBindPipeline(target.command, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
            bound_pipeline = draw.pipeline;
        }
        var constants = order.constants(.{
            .seq = draw_seq,
            .first = draw.first,
            .reverse_sum = 0,
        });
        switch (draw.pipeline.kind()) {
            .quad, .sprite => {
                pushConstants(target, &constants);
                drawInstances(target, draw);
                draw_calls += 1;
            },
            .mesh => draw_calls += recordMeshes(target, frame, draw, &constants),
            .custom, .texture => unreachable,
        }
    }
    assert(seq == order.seq_total);
    return draw_calls;
}

fn drawInstances(target: *const Target, draw: *const packed_mod.Draw) void {
    assert(draw.count > 0);
    assert(draw.pipeline.kind() == .quad or draw.pipeline.kind() == .sprite);
    vk.vkCmdDraw(
        target.command,
        instance_vertex_count * draw.count,
        1,
        instance_vertex_count * draw.first,
        0,
    );
}

fn pushConstants(target: *const Target, constants: *const vk_types.PushConstants) void {
    assert(constants.seq_total > 0);
    assert(constants.depth_scale > 0);
    vk.vkCmdPushConstants(
        target.command,
        target.layout,
        vk.VK_SHADER_STAGE_VERTEX_BIT,
        0,
        @sizeOf(vk_types.PushConstants),
        constants,
    );
}

/// `constants` carries the draw's sequence offset. A strip or point cloud uses the instance
/// index for its own segments or points, so it records one draw per mesh, and its index
/// in `constants.mesh` selects both its record and, through that offset, its depth.
/// Consecutive triangle meshes with equal vertex counts share one instanced draw: the
/// instance index is the mesh index, so each instance reads its own mesh and paint-order
/// depth. Spinners paint 12 equal circles with distinct pulses, which emit cannot merge,
/// so a screen of spinners records a few draws instead of one per circle.
fn recordMeshes(
    target: *const Target,
    frame: *const PackedFrame,
    draw: *const packed_mod.Draw,
    constants: *vk_types.PushConstants,
) u32 {
    const meshes = frame.drawRange(draw, .mesh);
    assert(meshes.len == draw.count);
    assert(meshes.len > 0);
    if (draw.pipeline == .triangles) {
        // The shader reads the mesh index from gl_InstanceIndex, not constants.mesh.
        pushConstants(target, constants);
        return recordTriangleBatches(target, frame, draw);
    }
    for (meshes, draw.first..) |*mesh, index| {
        assert(mesh.count > 0);
        assert(mesh.first + mesh.count <= frame.mesh_points.len);
        constants.mesh = @intCast(index);
        pushConstants(target, constants);
        switch (draw.pipeline) {
            .strip_expanded => {
                assert(mesh.count >= 2);
                vk.vkCmdDraw(target.command, instance_vertex_count, mesh.count - 1, 0, 0);
            },
            .point_instanced => {
                vk.vkCmdDraw(target.command, instance_vertex_count, mesh.count, 0, 0);
            },
            .triangles, .quad, .glyph, .svg, .image, .custom, .texture => unreachable,
        }
    }
    return draw.count;
}

/// Returns the draw calls: one per run of equal vertex counts.
fn recordTriangleBatches(
    target: *const Target,
    frame: *const PackedFrame,
    draw: *const packed_mod.Draw,
) u32 {
    assert(draw.pipeline == .triangles);
    const meshes = frame.drawRange(draw, .mesh);
    const mesh_count: u32 = @intCast(meshes.len);
    var draw_calls: u32 = 0;
    var start: u32 = 0;
    while (start < mesh_count) {
        const count = triangleBatchCount(meshes[start..]);
        assert(count <= mesh_count - start);
        // Every instance indexes its own points and edge modes: check each one, not
        // only the batch's first, since the GPU does no bounds checks.
        for (meshes[start..][0..count]) |*mesh| {
            assert(mesh.first + mesh.count <= frame.mesh_points.len);
            assert(mesh.edge_first + @divExact(mesh.count, 3) <= frame.triangle_count);
        }
        const vertex_count = mesh_edges.draw_vertex_count(meshes[start].count);
        vk.vkCmdDraw(target.command, vertex_count, count, 0, draw.first + start);
        start += count;
        draw_calls += 1;
    }
    assert(start == mesh_count);
    assert(draw_calls <= mesh_count);
    return draw_calls;
}

fn triangleBatchCount(meshes: []const packed_mod.Mesh) u32 {
    assert(meshes.len > 0);
    assert(meshes[0].count % 3 == 0);
    var count: u32 = 1;
    while (count < meshes.len and meshes[count].count == meshes[0].count) count += 1;
    assert(count <= meshes.len);
    return count;
}

fn scissorRect(clip: packed_mod.Rect, target: *const Target) ?vk.Rect2D {
    const rect = scissor_rule.clipRect(clip, target.scale_x, target.scale_y, .{
        .width = target.extent.width,
        .height = target.extent.height,
    }) orelse return null;
    const area = target.area;
    assert(area.offset.x >= 0);
    assert(area.offset.y >= 0);
    const area_x: u32 = @intCast(area.offset.x);
    const area_y: u32 = @intCast(area.offset.y);
    const left = @max(rect.x, area_x);
    const top = @max(rect.y, area_y);
    const right = @min(rect.x + rect.width, area_x + area.extent.width);
    const bottom = @min(rect.y + rect.height, area_y + area.extent.height);
    if (right <= left) return null;
    if (bottom <= top) return null;
    return .{
        .offset = .{ .x = @intCast(left), .y = @intCast(top) },
        .extent = .{ .width = right - left, .height = bottom - top },
    };
}

// A batch must end exactly where the vertex count changes, in either direction, and cover
// the whole run when nothing changes. A count of one on a lone different mesh catches a
// split that runs one past the boundary.
test "triangle batches end at the first mesh with a different vertex count" {
    var meshes: [8]packed_mod.Mesh = undefined;
    for (&meshes) |*mesh| mesh.count = 63;
    try std.testing.expectEqual(@as(u32, 8), triangleBatchCount(&meshes));
    try std.testing.expectEqual(@as(u32, 1), triangleBatchCount(meshes[7..]));
    meshes[3].count = 3;
    meshes[5].count = 66;
    try std.testing.expectEqual(@as(u32, 3), triangleBatchCount(&meshes));
    try std.testing.expectEqual(@as(u32, 1), triangleBatchCount(meshes[3..]));
    try std.testing.expectEqual(@as(u32, 1), triangleBatchCount(meshes[4..]));
    try std.testing.expectEqual(@as(u32, 1), triangleBatchCount(meshes[5..]));
    try std.testing.expectEqual(@as(u32, 2), triangleBatchCount(meshes[6..]));
}
