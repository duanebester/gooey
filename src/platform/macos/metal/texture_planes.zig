//! The Metal side of texture slots: each slot's current frame as Metal textures that wrap
//! the producer's CVPixelBuffer, with no CPU copy and no staging.
//!
//! Zero-copy. A `CVMetalTextureCache` created at init wraps a pixel buffer's IOSurface
//! planes as MTLTextures: r8 luma and rg8 chroma for NV12, one bgra8 plane for BGRA.
//!
//! Lifetime. A slot's `current` frame holds a retained pixel buffer and its plane
//! wrappers. When a frame encodes a draw of the slot, the frame-in-flight row at the
//! renderer's slot index retains the same frame again. `FrameSlots.acquire` waits for that
//! index's previous command buffer to complete before the index is reused, and `retire`
//! releases the row right after, so the GPU never samples a released IOSurface. Live
//! references per slot are at most `in_flight_count + 1`.
//!
//! Resource sketch (§2, §7). Gooey's bookkeeping is fixed: `current` and `rows` are
//! inline arrays of `MAX_TEXTURE_SLOTS` x (`MAX_FRAMES_IN_FLIGHT` + 1) entries of 48 B.
//! The CVMetalTexture wrappers are OS objects the cache creates per new frame; they
//! reference decoder-owned IOSurfaces and copy no pixels. At most one new frame per slot
//! per display tick, so at most 2 x `slot_count_max` wrappers are created per tick and
//! 2 x `slot_count_max` x (`in_flight_count` + 1) are alive. The cache is flushed once
//! per frame. A frame larger than the slot budget is refused, not drawn.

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

/// CoreVideo pixel format codes.
pub const format_bgra: u32 = 0x42475241; // 'BGRA'
pub const format_nv12_video: u32 = 0x34323076; // '420v'
pub const format_nv12_full: u32 = 0x34323066; // '420f'

const plane_count_max: u32 = 2;
const row_count = limits_mod.MAX_FRAMES_IN_FLIGHT;
const slot_count_max = limits_mod.MAX_TEXTURE_SLOTS;

/// One frame of a slot, owning one retain of its pixel buffer and plane wrappers.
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

/// Pulls a slot's frame for a display time. Called on the render thread only; the
/// handoff is the producer the main thread published for the slot.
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
    rows: [row_count][slot_count_max]Frame,
    /// Frames refused because their size or format is outside the budget; logged once.
    refused_count: u32,

    pub fn init(
        self: *TexturePlanes,
        device: objc.Object,
        limits: *const limits_mod.TextureLimits,
    ) !void {
        assert(limits.check() == null);
        assert(device.value != null);
        self.limits = limits.*;
        self.current = @splat(.{});
        self.rows = @splat(@splat(.{}));
        self.refused_count = 0;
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

    /// Releases the frames row `index` kept alive. Call after `FrameSlots.acquire` waited
    /// for that index's command buffer, before the row is filled again.
    pub fn retireRow(self: *TexturePlanes, index: u32) void {
        assert(index < row_count);
        for (&self.rows[index]) |*frame| frame.release();
        assert(self.rows[index][0].buffer == null);
    }

    /// Asks `producer` for each slot in `mask` that has a handoff for its frame at
    /// `host_time_s`. Returns the mask of slots that got a new frame.
    pub fn pull(
        self: *TexturePlanes,
        slots: *texture_slots.TextureSlots,
        mask: u16,
        producer: Producer,
        host_time_s: f64,
    ) u16 {
        assert(host_time_s >= 0);
        const cache = self.cache orelse return 0;
        // A close withdrawing a handoff waits until this pull no longer uses it.
        slots.beginPull();
        defer slots.endPull();
        var updated: u16 = 0;
        var index: u8 = 0;
        while (index < self.limits.slot_count_max) : (index += 1) {
            if (mask & (@as(u16, 1) << @intCast(index)) == 0) continue;
            const handoff = slots.handoffAt(index);
            if (handoff == texture_slots.handoff_none) continue;
            const buffer = producer.copy_frame(producer.context, handoff, host_time_s) orelse
                continue;
            if (self.replace(cache, index, buffer)) updated |= @as(u16, 1) << @intCast(index);
        }
        CVMetalTextureCacheFlush(cache, 0);
        assert(updated & ~mask == 0);
        return updated;
    }

    /// Makes `buffer`, which the caller retained once, slot `index`'s current frame.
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
            frame.planes[0] = wrapPlane(cache, buffer, .bgra8unorm, 0) orelse return false;
            frame.conversion = .rgb;
            return true;
        }
        frame.planes[0] = wrapPlane(cache, buffer, .r8unorm, 0) orelse return false;
        frame.planes[1] = wrapPlane(cache, buffer, .rg8unorm, 1) orelse return false;
        const range: texture_color.Range = if (format == format_nv12_full) .full else .video;
        frame.conversion = texture_color.ycbcr(matrixOf(buffer, @intCast(height)), range, .sdr);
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

    /// Binds slot `index`'s planes and conversion for the draws that follow, and keeps its
    /// frame alive in row `row` until that frame's command buffer completes. Returns false,
    /// binding nothing, when the slot has no frame yet.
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
};

fn wrapPlane(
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
        std.log.err("CVMetalTextureCacheCreateTextureFromImage failed: {d}", .{status});
        return null;
    }
    return texture.?;
}

/// The buffer's YCbCr matrix attachment: 601 when it says so, otherwise 709 (which SMPTE
/// 240M approximates), or the size-based fallback when it has none.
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
