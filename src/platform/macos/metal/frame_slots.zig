const std = @import("std");
const assert = std.debug.assert;

const objc = @import("objc");
const pipelines = @import("pipelines.zig");
const packed_frame = @import("../../../core/packed_frame.zig");
const backend = @import("../../../core/backend.zig");

const FrameBuffers = pipelines.FrameBuffers;
const Quad = packed_frame.Quad;
const Sprite = packed_frame.Sprite;
const MeshPoint = packed_frame.MeshPoint;
const EdgeModes = packed_frame.EdgeModes;
const Custom = packed_frame.Custom;
const TextureDraw = packed_frame.TextureDraw;

pub const Capacity = struct {
    quads: u32,
    sprites: u32,
    points: u32,
    triangles: u32,
    customs: u32,
    /// `ResourceLimits.textures.draw_count_frame_max`; zero creates no texture buffer.
    textures: u32,
    params_bytes: u32,
    staging_bytes: u32,

    pub fn fromLimits(limits: *const backend.RenderLimits) Capacity {
        assert(limits.paint.check() == null);
        assert(limits.atlas.upload_bytes_frame_max > 0);
        const paint = &limits.paint;
        return .{
            .quads = packed_frame.quadCapacity(paint),
            .sprites = packed_frame.spriteCapacity(paint),
            .points = @max(packed_frame.meshPointCapacity(paint), 1),
            .triangles = packed_frame.triangleCapacity(paint),
            .customs = paint.custom_draw_count_frame_max,
            .textures = limits.textures.draw_count_frame_max,
            .params_bytes = paint.custom_draw_count_frame_max * paint.shader_params_bytes_max,
            .staging_bytes = limits.atlas.upload_bytes_frame_max,
        };
    }

    pub fn slotBytes(self: *const Capacity) u64 {
        const bytes = @as(u64, self.quads) * @sizeOf(packed_frame.Quad) +
            @as(u64, self.sprites) * @sizeOf(packed_frame.Sprite) +
            @as(u64, self.points) * @sizeOf(packed_frame.MeshPoint) +
            @as(u64, self.triangles) * @sizeOf(packed_frame.EdgeModes) +
            @as(u64, self.customs) * @sizeOf(packed_frame.Custom) +
            @as(u64, self.textures) * @sizeOf(packed_frame.TextureDraw) + self.params_bytes +
            self.staging_bytes;
        assert(bytes > self.staging_bytes);
        return bytes;
    }
};

pub const FrameSlots = struct {
    quads: FrameBuffers,
    sprites: FrameBuffers,
    points: FrameBuffers,
    edge_modes: FrameBuffers,
    customs: FrameBuffers,
    textures: ?FrameBuffers,
    params: FrameBuffers,
    staging: FrameBuffers,
    command_buffers: [pipelines.frame_count_max]?objc.Object,
    capacity: Capacity,
    count: u32,
    index: u32,

    const Self = @This();

    pub fn init(self: *Self, device: objc.Object, limits: *const backend.RenderLimits) !void {
        const count = limits.frame.in_flight_count;
        assert(count <= pipelines.frame_count_max);
        const capacity = Capacity.fromLimits(limits);
        try checkWorkingSet(device, capacity.slotBytes() * count, count);
        const create = pipelines.createFrameBuffers;
        self.quads = try create(device, arrayBytes(Quad, capacity.quads), "quads", count);
        errdefer self.quads.release();
        self.sprites = try create(device, arrayBytes(Sprite, capacity.sprites), "sprites", count);
        errdefer self.sprites.release();
        const point_bytes = arrayBytes(MeshPoint, capacity.points);
        self.points = try create(device, point_bytes, "mesh_points", count);
        errdefer self.points.release();
        const edge_bytes = arrayBytes(EdgeModes, capacity.triangles);
        self.edge_modes = try create(device, edge_bytes, "edge_modes", count);
        errdefer self.edge_modes.release();
        self.customs = try create(device, arrayBytes(Custom, capacity.customs), "customs", count);
        errdefer self.customs.release();
        self.textures = if (capacity.textures > 0)
            try create(device, arrayBytes(TextureDraw, capacity.textures), "textures", count)
        else
            null;
        errdefer if (self.textures) |textures| textures.release();
        self.params = try create(device, capacity.params_bytes, "shader_params", count);
        errdefer self.params.release();
        self.staging = try create(device, capacity.staging_bytes, "atlas_staging", count);
        self.command_buffers = @splat(null);
        self.capacity = capacity;
        self.count = count;
        self.index = 0;
        assert(self.staging.count == count);
    }

    pub fn deinit(self: *Self) void {
        assert(self.count <= pipelines.frame_count_max);
        for (self.command_buffers[0..self.count]) |*slot| waitAndRelease(slot);
        self.staging.release();
        self.params.release();
        if (self.textures) |textures| textures.release();
        self.customs.release();
        self.edge_modes.release();
        self.points.release();
        self.sprites.release();
        self.quads.release();
        self.* = undefined;
    }

    pub fn acquire(self: *Self) void {
        assert(self.index < self.count);
        waitAndRelease(&self.command_buffers[self.index]);
        assert(self.command_buffers[self.index] == null);
    }

    /// Blocks until every committed command buffer has been scheduled on the GPU, so no
    /// work is still being submitted when the app must stop using it.
    pub fn waitUntilScheduled(self: *const Self) void {
        assert(self.count <= pipelines.frame_count_max);
        for (self.command_buffers[0..self.count]) |slot| {
            const command_buffer = slot orelse continue;
            assert(command_buffer.value != null);
            command_buffer.msgSend(void, "waitUntilScheduled", .{});
        }
    }

    pub fn retire(self: *Self, command_buffer: objc.Object) void {
        assert(self.index < self.count);
        assert(self.command_buffers[self.index] == null);
        self.command_buffers[self.index] = command_buffer;
        self.index = (self.index + 1) % self.count;
    }

    pub fn copyFrame(self: *const Self, frame: *const packed_frame.PackedFrame) void {
        assert(self.command_buffers[self.index] == null);
        const index = self.index;
        const capacity = &self.capacity;
        copyInto(Quad, self.quads.at(index), capacity.quads, frame.quadList());
        copyInto(Sprite, self.sprites.at(index), capacity.sprites, frame.spriteList());
        copyInto(MeshPoint, self.points.at(index), capacity.points, frame.mesh_points);
        copyInto(EdgeModes, self.edge_modes.at(index), capacity.triangles, frame.edgeModeList());
        copyInto(Custom, self.customs.at(index), capacity.customs, frame.customList());
        if (self.textures) |textures| {
            const list = frame.textureList();
            if (list.len > 0) copyInto(TextureDraw, textures.at(index), capacity.textures, list);
        } else assert(frame.texture_count == 0);
        copyInto(u8, self.params.at(index), capacity.params_bytes, frame.params);
    }

    pub fn stagingBuffer(self: *const Self) objc.Object {
        assert(self.command_buffers[self.index] == null);
        return self.staging.at(self.index);
    }
};

fn arrayBytes(comptime T: type, count: u32) u64 {
    assert(count > 0);
    return @as(u64, count) * @sizeOf(T);
}

fn copyInto(comptime T: type, buffer: objc.Object, capacity: u32, source: []const T) void {
    assert(capacity > 0);
    assert(buffer.value != null);
    if (source.len > capacity) {
        std.debug.panic("Metal frame slot for {s} holds {d}, the frame has {d}: the " ++
            "renderer's RenderLimits and the window's packed frame disagree.", .{
            @typeName(T),
            capacity,
            source.len,
        });
    }
    const target = pipelines.frameBufferContents(T, buffer);
    @memcpy(target[0..source.len], source);
}

fn waitAndRelease(slot: *?objc.Object) void {
    const command_buffer = slot.* orelse return;
    assert(command_buffer.value != null);
    command_buffer.msgSend(void, "waitUntilCompleted", .{});
    command_buffer.release();
    slot.* = null;
    assert(slot.* == null);
}

fn checkWorkingSet(device: objc.Object, reservation_bytes: u64, frame_count: u32) !void {
    assert(reservation_bytes > 0);
    assert(frame_count > 0);
    const working_set_bytes_max: u64 = device.msgSend(u64, "recommendedMaxWorkingSetSize", .{});
    // Zero means the device publishes no working-set limit, as the iOS Simulator's does;
    // macOS and iOS 16+ hardware report one, and the reservation is checked against it.
    if (working_set_bytes_max == 0) return;
    if (reservation_bytes <= working_set_bytes_max) return;
    std.log.err(
        "Metal frame reservation of {d} B per window ({d} frames in flight, " ++
            "ResourceLimits.paint and .atlas) exceeds the device's " ++
            "recommendedMaxWorkingSetSize of {d} B.",
        .{ reservation_bytes, frame_count, working_set_bytes_max },
    );
    return error.FrameReservationExceedsWorkingSet;
}
