const std = @import("std");
const assert = std.debug.assert;
const objc = @import("objc");

const backend = @import("../../../core/backend.zig");
const packed_frame = @import("../../../core/packed_frame.zig");
const geometry = @import("../../../geometry/geometry.zig");
const limits_mod = @import("../../../core/limits.zig");
const mtl = @import("api.zig");
const pipelines_mod = @import("pipelines.zig");
const render_pass = @import("render_pass.zig");
const encode = @import("encode.zig");
const atlas_textures = @import("atlas_textures.zig");
const frame_slots = @import("frame_slots.zig");
pub const texture_planes = @import("texture_planes.zig");
const texture_slots = @import("../../../core/texture_slots.zig");

pub const Renderer = struct {
    device: objc.Object,
    command_queue: objc.Object,
    layer: objc.Object,
    pipelines: pipelines_mod.Pipelines,
    atlas: atlas_textures.AtlasTextures,
    slots: frame_slots.FrameSlots,
    planes: texture_planes.TexturePlanes,
    /// Paint-order depth for the opaque prepass, sized for the largest framebuffer the
    /// budget allows so resizing never reallocates. Memoryless on Apple GPUs, where the
    /// tile memory holds it and it costs no RAM.
    depth: objc.Object,
    command_buffer: ?objc.Object,
    blit: ?objc.Object,
    staging_used_bytes: u32,
    size_px: backend.SizePx,
    limits: backend.RenderLimits,
    frame_skip_logged: bool,
    last_drawable: ?objc.Object,

    const Self = @This();

    comptime {
        backend.verifyRenderer(Self);
    }

    pub noinline fn initInPlace(
        self: *Self,
        surface: *const backend.Surface,
        render_limits: *const backend.RenderLimits,
    ) !void {
        assert(surface.scale_factor > 0);
        assert(render_limits.paint.check() == null);
        const native = surface.native orelse return error.SurfaceMissing;
        try checkSize(surface.size_px, &render_limits.window);
        const device_ptr = mtl.MTLCreateSystemDefaultDevice() orelse
            return error.MetalNotAvailable;
        const device = objc.Object.fromId(device_ptr);
        errdefer device.release();
        const queue_ptr = device.msgSend(?*anyopaque, "newCommandQueue", .{}) orelse
            return error.CommandQueueCreationFailed;
        const command_queue = objc.Object.fromId(queue_ptr);
        errdefer command_queue.release();
        const layer = objc.Object.fromId(native);
        configureLayer(layer, device, surface.size_px);

        assert(render_limits.shaders.len <= render_limits.paint.shader_count_max);
        self.pipelines = try pipelines_mod.Pipelines.init(device, &.{
            .shaders = render_limits.shaders,
            .params_stride = render_limits.paint.shader_params_bytes_max,
        });
        errdefer self.pipelines.deinit();
        self.atlas = try atlas_textures.AtlasTextures.init(device, &render_limits.atlas);
        errdefer self.atlas.deinit();
        try self.slots.init(device, render_limits);
        errdefer self.slots.deinit();
        try self.planes.init(device, &render_limits.textures);
        errdefer self.planes.deinit();
        self.depth = try createDepthTexture(device, &render_limits.window);
        self.device = device;
        self.command_queue = command_queue;
        self.layer = layer;
        self.command_buffer = null;
        self.blit = null;
        self.staging_used_bytes = 0;
        self.size_px = surface.size_px;
        self.limits = render_limits.*;
        self.frame_skip_logged = false;
        self.last_drawable = null;
        assert(self.slots.count == render_limits.frame.in_flight_count);
    }

    pub fn deinit(self: *Self) void {
        assert(self.device.value != null);
        if (self.command_buffer != null) self.commitWithoutDrawing();
        assert(self.command_buffer == null);
        self.slots.deinit();
        self.depth.release();
        self.planes.deinit();
        self.atlas.deinit();
        self.pipelines.deinit();
        self.command_queue.release();
        self.device.release();
        self.* = undefined;
    }

    /// Waits until the GPU has scheduled every frame already committed. iOS ends an app
    /// that submits GPU work in the background, so the host calls this before it leaves
    /// the foreground, with no draw in progress.
    pub fn waitUntilScheduled(self: *const Self) void {
        assert(self.device.value != null);
        assert(self.command_buffer == null);
        self.slots.waitUntilScheduled();
    }

    pub fn capabilities(self: *const Self) backend.Capabilities {
        assert(self.device.value != null);
        assert(self.slots.count > 0);
        return .{ .meshes = true, .custom_shaders = true, .textures = true };
    }

    pub fn resize(self: *Self, size_px: backend.SizePx) void {
        assert(size_px.width <= self.limits.window.framebuffer_width_max);
        assert(size_px.height <= self.limits.window.framebuffer_height_max);
        self.size_px = size_px;
        self.layer.msgSend(void, "setDrawableSize:", .{mtl.CGSize{
            .width = @floatFromInt(size_px.width),
            .height = @floatFromInt(size_px.height),
        }});
    }

    pub fn uploadAtlas(
        self: *Self,
        kind: backend.AtlasKind,
        dirty: backend.RectPx,
        pixels: []const u8,
    ) void {
        const byte_count = @as(u64, dirty.width) * dirty.height *
            atlas_textures.AtlasTextures.bytesPerPixel(kind);
        assert(pixels.len == byte_count);
        assert(byte_count > 0);
        const command_buffer = self.beginFrame();
        const offset = std.mem.alignForward(u64, self.staging_used_bytes, 4);
        const capacity = self.slots.capacity.staging_bytes;
        if (offset + byte_count > capacity) {
            std.debug.panic("Metal atlas staging exhausted: capacity {d} B " ++
                "(ResourceLimits.atlas.upload_bytes_frame_max), {d} B in use, {d} B " ++
                "requested for the {t} atlas.", .{ capacity, offset, byte_count, kind });
        }
        const staging = self.slots.stagingBuffer();
        const target = pipelines_mod.frameBufferContents(u8, staging);
        @memcpy(target[offset..][0..pixels.len], pixels);
        self.staging_used_bytes = @intCast(offset + byte_count);
        const blit = self.blit orelse self.beginBlit(command_buffer);
        self.atlas.encodeCopy(blit, staging, .{
            .kind = kind,
            .dirty = dirty,
            .offset = @intCast(offset),
        });
    }

    pub fn pullTextures(
        self: *Self,
        slots: *texture_slots.TextureSlots,
        mask: u16,
        producer: texture_planes.Producer,
        host_time_s: f64,
    ) u16 {
        assert(self.device.value != null);
        assert(host_time_s >= 0);
        if (mask == 0) return 0;
        return self.planes.pull(slots, mask, producer, host_time_s);
    }

    pub fn draw(
        self: *Self,
        frame: *const backend.PackedFrame,
        viewport: backend.Viewport,
        clear: geometry.Color,
    ) void {
        assert(viewport.scale_factor > 0);
        assert(viewport.size_px.width == self.size_px.width);
        assert(viewport.size_px.height == self.size_px.height);
        self.last_drawable = null;
        const command_buffer = self.beginFrame();
        self.endBlit();
        if (viewport.size_px.width == 0 or viewport.size_px.height == 0) {
            self.commitWithoutDrawing();
            return;
        }
        self.slots.copyFrame(frame);
        const pass = self.beginPass(command_buffer, clear) orelse {
            self.logFrameSkipped(frame.frame_number);
            self.commitWithoutDrawing();
            return;
        };
        render_pass.setViewport(pass.encoder, viewport.size_px);
        self.bindFrame(pass.encoder, viewport, frame.shader_time_s);
        encode.encodeDraws(pass.encoder, frame, .{
            .pipelines = &self.pipelines,
            .planes = &self.planes,
            .row = self.slots.index,
        });
        render_pass.finishAndPresent(pass.encoder, command_buffer, pass.drawable);
        self.last_drawable = pass.drawable;
        self.retireFrame(command_buffer);
    }

    fn bindFrame(
        self: *const Self,
        encoder: objc.Object,
        viewport: backend.Viewport,
        shader_time_s: f32,
    ) void {
        assert(viewport.size_px.width > 0);
        assert(viewport.size_px.height > 0);
        assert(shader_time_s >= 0);
        const index = self.slots.index;
        const scale = viewport.scale_factor;
        encode.bindFrame(encoder, .{
            .quads = self.slots.quads.at(index),
            .sprites = self.slots.sprites.at(index),
            .points = self.slots.points.at(index),
            .edge_modes = self.slots.edge_modes.at(index),
            .customs = self.slots.customs.at(index),
            .texture_draws = if (self.slots.textures) |draws| draws.at(index) else null,
            .params = self.slots.params.at(index),
            .shade_frame = .{ .time_s = shader_time_s, .scale = scale },
            .textures = .{ self.atlas.glyph, self.atlas.svg, self.atlas.image },
            .viewport_logical = .{
                @as(f32, @floatFromInt(viewport.size_px.width)) / scale,
                @as(f32, @floatFromInt(viewport.size_px.height)) / scale,
            },
        });
    }

    fn beginFrame(self: *Self) objc.Object {
        if (self.command_buffer) |command_buffer| return command_buffer;
        assert(self.blit == null);
        self.slots.acquire();
        self.planes.retireRow(self.slots.index);
        const command_buffer = self.command_queue.msgSend(objc.Object, "commandBuffer", .{})
            .msgSend(objc.Object, "retain", .{});
        self.command_buffer = command_buffer;
        self.staging_used_bytes = 0;
        assert(self.command_buffer != null);
        return command_buffer;
    }

    fn beginBlit(self: *Self, command_buffer: objc.Object) objc.Object {
        assert(self.blit == null);
        const blit_ptr = command_buffer.msgSend(?*anyopaque, "blitCommandEncoder", .{}) orelse
            std.debug.panic("Metal blitCommandEncoder failed for an atlas upload.", .{});
        const blit = objc.Object.fromId(blit_ptr);
        self.blit = blit;
        return blit;
    }

    fn endBlit(self: *Self) void {
        const blit = self.blit orelse return;
        assert(self.command_buffer != null);
        blit.msgSend(void, "endEncoding", .{});
        self.blit = null;
    }

    const Pass = struct { encoder: objc.Object, drawable: objc.Object };

    fn beginPass(self: *Self, command_buffer: objc.Object, clear: geometry.Color) ?Pass {
        assert(self.blit == null);
        assert(self.command_buffer != null);
        const drawable = render_pass.getNextDrawable(self.layer) orelse return null;
        const descriptor = render_pass.createSimpleRenderPass(.{
            .texture = drawable.texture,
            .clear_color = clear,
            .load_action = .clear,
            .store_action = .store,
        }) orelse return null;
        attachDepth(descriptor, self.depth);
        const encoder = render_pass.createEncoder(command_buffer, descriptor) orelse return null;
        return .{ .encoder = encoder, .drawable = drawable.drawable };
    }

    /// Commits atlas uploads encoded outside `draw`: a hidden window keeps its atlases
    /// current this way on the main thread while its render thread draws nothing.
    pub fn commitUploads(self: *Self) void {
        if (self.command_buffer == null) return;
        self.commitWithoutDrawing();
        assert(self.command_buffer == null);
    }

    fn commitWithoutDrawing(self: *Self) void {
        const command_buffer = self.command_buffer.?;
        self.endBlit();
        command_buffer.msgSend(void, "commit", .{});
        self.retireFrame(command_buffer);
    }

    fn retireFrame(self: *Self, command_buffer: objc.Object) void {
        assert(self.blit == null);
        assert(self.command_buffer.?.value == command_buffer.value);
        self.slots.retire(command_buffer);
        self.command_buffer = null;
    }

    fn logFrameSkipped(self: *Self, frame_number: u64) void {
        assert(self.command_buffer != null);
        if (self.frame_skip_logged) return;
        self.frame_skip_logged = true;
        std.log.err("Metal frame {d} not drawn: the layer gave no drawable. " ++
            "Later skipped frames are not logged.", .{frame_number});
    }
};

const drawable_count: u32 = 3;

comptime {
    assert(drawable_count >= limits_mod.MIN_FRAMES_IN_FLIGHT);
    assert(drawable_count == limits_mod.MAX_FRAMES_IN_FLIGHT);
}

fn attachDepth(descriptor: objc.Object, depth: objc.Object) void {
    assert(descriptor.value != null);
    assert(depth.value != null);
    const attachment = descriptor.msgSend(objc.Object, "depthAttachment", .{});
    attachment.msgSend(void, "setTexture:", .{depth.value});
    attachment.msgSend(void, "setLoadAction:", .{@backingInt(mtl.MTLLoadAction.clear)});
    attachment.msgSend(void, "setStoreAction:", .{@backingInt(mtl.MTLStoreAction.dont_care)});
    attachment.msgSend(void, "setClearDepth:", .{@as(f64, 1.0)});
}

const gpu_family_apple1: c_long = 1001;

fn createDepthTexture(device: objc.Object, window: *const limits_mod.WindowLimits) !objc.Object {
    assert(window.framebuffer_width_max > 0);
    assert(window.framebuffer_height_max > 0);
    const Descriptor = objc.getClass("MTLTextureDescriptor") orelse return error.ClassNotFound;
    const descriptor = Descriptor.msgSend(
        objc.Object,
        "texture2DDescriptorWithPixelFormat:width:height:mipmapped:",
        .{
            @backingInt(pipelines_mod.depth_format),
            @as(c_ulong, window.framebuffer_width_max),
            @as(c_ulong, window.framebuffer_height_max),
            false,
        },
    );
    const usage = mtl.MTLTextureUsage.render_target_only;
    descriptor.msgSend(void, "setUsage:", .{@as(c_ulong, @bitCast(usage))});
    const tile_memory = device.msgSend(bool, "supportsFamily:", .{gpu_family_apple1});
    const storage: mtl.MTLStorageMode = if (tile_memory) .memoryless else .private;
    descriptor.msgSend(void, "setStorageMode:", .{@backingInt(storage)});
    const texture_ptr = device.msgSend(?*anyopaque, "newTextureWithDescriptor:", .{
        descriptor.value,
    }) orelse return error.DepthTextureCreationFailed;
    const texture = objc.Object.fromId(texture_ptr);
    assert(texture.msgSend(c_ulong, "width", .{}) == window.framebuffer_width_max);
    return texture;
}

fn checkSize(size_px: backend.SizePx, window: *const limits_mod.WindowLimits) !void {
    assert(window.framebuffer_width_max > 0);
    assert(window.framebuffer_height_max > 0);
    if (size_px.width > window.framebuffer_width_max) return error.WindowTooLarge;
    if (size_px.height > window.framebuffer_height_max) return error.WindowTooLarge;
}

fn configureLayer(
    layer: objc.Object,
    device: objc.Object,
    size_px: backend.SizePx,
) void {
    assert(layer.value != null);
    assert(device.value != null);
    layer.msgSend(void, "setDevice:", .{device.value});
    layer.msgSend(void, "setDrawableSize:", .{mtl.CGSize{
        .width = @floatFromInt(size_px.width),
        .height = @floatFromInt(size_px.height),
    }});
    layer.msgSend(void, "setMaximumDrawableCount:", .{@as(c_ulong, drawable_count)});
    const drawable_count_max = layer.msgSend(c_ulong, "maximumDrawableCount", .{});
    assert(drawable_count_max == drawable_count);
}
