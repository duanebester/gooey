const std = @import("std");
const assert = std.debug.assert;

const objc = @import("objc");
const mtl = @import("api.zig");
const limits_mod = @import("../../../core/limits.zig");
const texture_color = @import("../../../core/texture_color.zig");
const texture_slots = @import("../../../core/texture_slots.zig");

pub const CVPixelBufferRef = *opaque {};
const CVMetalTextureRef = *opaque {};
const CVMetalTextureCacheRef = *opaque {};
const CFTypeRef = *const anyopaque;
const CFStringRef = *const anyopaque;

extern "c" fn CVMetalTextureCacheCreate(
    allocator: ?*anyopaque,
    cache_attributes: ?*anyopaque,
    device: objc.c.id,
    texture_attributes: ?*anyopaque,
    cache_out: *?CVMetalTextureCacheRef,
) i32;
extern "c" fn CVMetalTextureCacheCreateTextureFromImage(
    allocator: ?*anyopaque,
    cache: CVMetalTextureCacheRef,
    image: CVPixelBufferRef,
    texture_attributes: ?*anyopaque,
    pixel_format: c_ulong,
    width: usize,
    height: usize,
    plane_index: usize,
    texture_out: *?CVMetalTextureRef,
) i32;
extern "c" fn CVMetalTextureCacheFlush(cache: CVMetalTextureCacheRef, options: u64) void;
extern "c" fn CVMetalTextureGetTexture(texture: CVMetalTextureRef) objc.c.id;
extern "c" fn CVPixelBufferRetain(buffer: CVPixelBufferRef) CVPixelBufferRef;
extern "c" fn CVPixelBufferRelease(buffer: CVPixelBufferRef) void;
extern "c" fn CVPixelBufferGetPixelFormatType(buffer: CVPixelBufferRef) u32;
extern "c" fn CVPixelBufferGetWidth(buffer: CVPixelBufferRef) usize;
extern "c" fn CVPixelBufferGetHeight(buffer: CVPixelBufferRef) usize;
extern "c" fn CVPixelBufferGetWidthOfPlane(buffer: CVPixelBufferRef, plane: usize) usize;
extern "c" fn CVPixelBufferGetHeightOfPlane(buffer: CVPixelBufferRef, plane: usize) usize;
extern "c" fn CVBufferCopyAttachment(
    buffer: CVPixelBufferRef,
    key: CFStringRef,
    mode: ?*u32,
) ?CFTypeRef;
extern "c" fn CFEqual(a: CFTypeRef, b: CFTypeRef) bool;
extern "c" fn CFRetain(object: CFTypeRef) CFTypeRef;
extern "c" fn CFRelease(object: CFTypeRef) void;
extern "c" var kCVImageBufferYCbCrMatrixKey: CFStringRef;
extern "c" var kCVImageBufferYCbCrMatrix_ITU_R_601_4: CFStringRef;

pub const format_bgra: u32 = 0x42475241;
pub const format_nv12_video: u32 = 0x34323076;
pub const format_nv12_full: u32 = 0x34323066;

const plane_count_max: u32 = 2;
const row_count = limits_mod.MAX_FRAMES_IN_FLIGHT;
const slot_count_max = limits_mod.MAX_TEXTURE_SLOTS;

const Frame = struct {
    buffer: ?CVPixelBufferRef = null,
    planes: [plane_count_max]?CVMetalTextureRef = .{ null, null },
    conversion: texture_color.Conversion = .rgb,

    fn retainCopy(self: *const Frame) Frame {
        const buffer = self.buffer.?;
        _ = CVPixelBufferRetain(buffer);
        for (self.planes) |plane| {
            if (plane) |texture| _ = CFRetain(texture);
        }
        return self.*;
    }

    fn release(self: *Frame) void {
        const buffer = self.buffer orelse return;
        for (self.planes) |plane| {
            if (plane) |texture| CFRelease(texture);
        }
        CVPixelBufferRelease(buffer);
        self.* = .{};
        assert(self.buffer == null);
    }
};

pub const Producer = struct {
    context: *anyopaque,
    copy_frame: *const fn (
        context: *anyopaque,
        handoff: texture_slots.Handoff,
        host_time_s: f64,
    ) ?CVPixelBufferRef,
};

pub const TexturePlanes = struct {
    cache: ?CVMetalTextureCacheRef,
    limits: limits_mod.TextureLimits,
    current: [slot_count_max]Frame,
    current_publish_count: [slot_count_max]u32,
    rows: [row_count][slot_count_max]Frame,
    refused_count: u32,
    wrap_failed_count: u32,

    pub fn init(
        self: *TexturePlanes,
        device: objc.Object,
        limits: *const limits_mod.TextureLimits,
    ) !void {
        assert(limits.check() == null);
        assert(device.value != null);
        self.limits = limits.*;
        self.current = @splat(.{});
        self.current_publish_count = @splat(0);
        self.rows = @splat(@splat(.{}));
        self.refused_count = 0;
        self.wrap_failed_count = 0;
        self.cache = null;
        if (limits.slot_count_max == 0) return;
        var cache: ?CVMetalTextureCacheRef = null;
        const status = CVMetalTextureCacheCreate(null, null, device.value, null, &cache);
        if (status != 0) return error.TextureCacheCreationFailed;
        self.cache = cache.?;
        assert(self.cache != null);
    }

    pub fn deinit(self: *TexturePlanes) void {
        for (&self.rows) |*row| {
            for (row) |*frame| frame.release();
        }
        for (&self.current) |*frame| frame.release();
        if (self.cache) |cache| CFRelease(cache);
        self.* = undefined;
    }

    pub fn retireRow(self: *TexturePlanes, index: u32) void {
        assert(index < row_count);
        for (&self.rows[index]) |*frame| frame.release();
        assert(self.rows[index][0].buffer == null);
    }

    pub fn pull(
        self: *TexturePlanes,
        slots: *texture_slots.TextureSlots,
        mask: u16,
        producer: Producer,
        host_time_s: f64,
    ) u16 {
        assert(host_time_s >= 0);
        const cache = self.cache orelse return 0;
        slots.beginPull();
        defer slots.endPull();
        var updated: u16 = 0;
        var index: u8 = 0;
        while (index < self.limits.slot_count_max) : (index += 1) {
            if (mask & (@as(u16, 1) << @intCast(index)) == 0) continue;
            const handoff = slots.handoffAt(index);
            if (handoff == texture_slots.handoff_none) continue;
            self.dropStale(index, slots.publishCountAt(index));
            const buffer = producer.copy_frame(producer.context, handoff, host_time_s) orelse
                continue;
            if (self.replace(cache, index, buffer)) updated |= @as(u16, 1) << @intCast(index);
        }
        CVMetalTextureCacheFlush(cache, 0);
        assert(updated & ~mask == 0);
        return updated;
    }

    fn dropStale(self: *TexturePlanes, index: u8, publish_count: u32) void {
        assert(index < self.limits.slot_count_max);
        if (self.current_publish_count[index] == publish_count) return;
        self.current[index].release();
        self.current_publish_count[index] = publish_count;
        assert(self.current[index].buffer == null);
    }

    fn replace(
        self: *TexturePlanes,
        cache: CVMetalTextureCacheRef,
        index: u8,
        buffer: CVPixelBufferRef,
    ) bool {
        var frame: Frame = .{ .buffer = buffer };
        if (!self.wrap(cache, &frame)) {
            frame.release();
            return false;
        }
        self.current[index].release();
        self.current[index] = frame;
        assert(self.current[index].planes[0] != null);
        return true;
    }

    fn wrap(self: *TexturePlanes, cache: CVMetalTextureCacheRef, frame: *Frame) bool {
        const buffer = frame.buffer.?;
        const width = CVPixelBufferGetWidth(buffer);
        const height = CVPixelBufferGetHeight(buffer);
        const format = CVPixelBufferGetPixelFormatType(buffer);
        if (!self.accepts(format, width, height)) return false;
        assert(width > 0);
        assert(height > 0);
        if (format == format_bgra) {
            frame.planes[0] = self.wrapPlane(cache, buffer, .bgra8unorm, 0) orelse return false;
            frame.conversion = .rgb;
            return true;
        }
        frame.planes[0] = self.wrapPlane(cache, buffer, .r8unorm, 0) orelse return false;
        frame.planes[1] = self.wrapPlane(cache, buffer, .rg8unorm, 1) orelse return false;
        const range: texture_color.Range = if (format == format_nv12_full) .full else .video;
        frame.conversion = texture_color.ycbcr(matrixOf(buffer, @intCast(height)), range);
        return true;
    }

    fn accepts(self: *TexturePlanes, format: u32, width: usize, height: usize) bool {
        const nv12 = format == format_nv12_video or format == format_nv12_full;
        const format_ok = (nv12 and self.limits.formats.nv12) or
            (format == format_bgra and self.limits.formats.bgra8);
        const size_ok = width > 0 and height > 0 and width <= self.limits.frame_width_max and
            height <= self.limits.frame_height_max;
        if (format_ok and size_ok) return true;
        if (self.refused_count == 0) {
            std.log.err("texture slot frame refused: format 0x{x} {d}x{d}, budget " ++
                "ResourceLimits.textures allows {d}x{d} (nv12 {}, bgra8 {}). Later " ++
                "refusals are counted, not logged.", .{
                format,
                width,
                height,
                self.limits.frame_width_max,
                self.limits.frame_height_max,
                self.limits.formats.nv12,
                self.limits.formats.bgra8,
            });
        }
        self.refused_count +|= 1;
        return false;
    }

    pub fn bind(self: *TexturePlanes, encoder: objc.Object, index: u8, row: u32) bool {
        assert(index < self.limits.slot_count_max);
        assert(row < row_count);
        const frame = &self.current[index];
        if (frame.buffer == null) return false;
        if (self.rows[row][index].buffer != frame.buffer) {
            self.rows[row][index].release();
            self.rows[row][index] = frame.retainCopy();
        }
        const shaders = @import("shaders.zig");
        const first = CVMetalTextureGetTexture(frame.planes[0].?);
        const second = if (frame.planes[1]) |plane| CVMetalTextureGetTexture(plane) else first;
        encoder.msgSend(void, "setFragmentTexture:atIndex:", .{
            first,
            @as(c_ulong, shaders.texture_plane_first),
        });
        encoder.msgSend(void, "setFragmentTexture:atIndex:", .{
            second,
            @as(c_ulong, shaders.texture_plane_second),
        });
        encoder.msgSend(void, "setFragmentBytes:length:atIndex:", .{
            @as(*const anyopaque, @ptrCast(&frame.conversion)),
            @as(c_ulong, @sizeOf(texture_color.Conversion)),
            @as(c_ulong, shaders.fragment_buffer_conversion),
        });
        assert(self.rows[row][index].buffer == frame.buffer);
        return true;
    }

    fn wrapPlane(
        self: *TexturePlanes,
        cache: CVMetalTextureCacheRef,
        buffer: CVPixelBufferRef,
        format: mtl.MTLPixelFormat,
        plane: usize,
    ) ?CVMetalTextureRef {
        assert(plane < plane_count_max);
        const planar = format != .bgra8unorm;
        var width = CVPixelBufferGetWidth(buffer);
        var height = CVPixelBufferGetHeight(buffer);
        if (planar) {
            width = CVPixelBufferGetWidthOfPlane(buffer, plane);
            height = CVPixelBufferGetHeightOfPlane(buffer, plane);
        }
        assert(width > 0);
        assert(height > 0);
        var texture: ?CVMetalTextureRef = null;
        const status = CVMetalTextureCacheCreateTextureFromImage(
            null,
            cache,
            buffer,
            null,
            @backingInt(format),
            width,
            height,
            plane,
            &texture,
        );
        if (status != 0) {
            if (self.wrap_failed_count == 0) {
                std.log.err("CVMetalTextureCacheCreateTextureFromImage failed: {d}. Later " ++
                    "failures are counted, not logged.", .{status});
            }
            self.wrap_failed_count +|= 1;
            return null;
        }
        return texture.?;
    }
};

fn matrixOf(buffer: CVPixelBufferRef, height: u32) texture_color.Matrix {
    assert(height > 0);
    const value = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, null) orelse
        return texture_color.Matrix.fallback(height);
    defer CFRelease(value);
    if (CFEqual(value, kCVImageBufferYCbCrMatrix_ITU_R_601_4)) return .bt601;
    return .bt709;
}

comptime {
    assert(slot_count_max <= 16);
    assert(row_count >= limits_mod.MIN_FRAMES_IN_FLIGHT);
}
