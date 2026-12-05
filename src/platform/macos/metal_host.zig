//! What the macOS and iOS core hosts share: a render thread paced by a CADisplayLink, the
//! main-queue tick dispatch, and the presenter that draws a packed core frame into a
//! CAMetalLayer with the shared Metal renderer.
//!
//! Only the window system differs between the two hosts (AppKit or UIKit). Both create a
//! CADisplayLink with `displayLinkWithTarget:selector:` (an `NSView` instance method on
//! macOS, a `CADisplayLink` class method on iOS), run it on a dedicated thread's run loop,
//! and draw through `FramePresenter`, so frame pacing and presentation behave the same.
//!
//! Resource sketch: one render thread, one display link, one deadline timer, and one
//! presenter per window, all created during initialization. A callback handles at most one
//! `presentBuilt` (one command buffer, one drawable) or one coalesced main tick request.
//! A parked window has neither callbacks nor main ticks until an event or deadline.
//!
//! Texture slots. A tick with no built frame in flight but a slot demanding frames (a
//! playing video) re-presents the last packed frame when a slot got a new frame: one
//! command buffer and drawable, no rebuild, pack, or atlas upload, and no main-thread
//! work. The link keeps running while any slot demands frames.

const std = @import("std");
const objc = @import("objc");
const metal = @import("metal/metal.zig");
const core_window = @import("../../core/window.zig");
const core_backend = @import("../../core/backend.zig");
const records = @import("../../core/records.zig");
const frame_trace = @import("../../core/frame_trace.zig");
const limits_mod = @import("../../core/limits.zig");
const core_tick = @import("../../core/tick.zig");
const texture_slots = @import("../../core/texture_slots.zig");
pub const video = @import("video.zig");

const assert = std.debug.assert;
const dispatch = std.c.dispatch;

pub const CFRunLoopRef = *opaque {};
extern "c" fn CFRunLoopGetCurrent() CFRunLoopRef;
extern "c" fn CFRunLoopRun() void;
extern "c" fn CFRunLoopStop(loop: CFRunLoopRef) void;
extern "c" fn pthread_set_qos_class_self_np(qos: c_uint, relative_priority: c_int) c_int;
extern "c" fn dispatch_async_f(
    queue: *anyopaque,
    context: ?*anyopaque,
    work: *const fn (context: ?*anyopaque) callconv(.c) void,
) void;
extern "c" fn dispatch_after_f(
    when: u64,
    queue: *anyopaque,
    context: ?*anyopaque,
    work: *const fn (context: ?*anyopaque) callconv(.c) void,
) void;
extern "c" fn dispatch_time(when: u64, delta_ns: i64) u64;
extern "c" var _dispatch_main_q: u8;
extern "c" var NSRunLoopCommonModes: objc.c.id;
extern "c" fn CACurrentMediaTime() f64;

const CAFrameRateRange = extern struct { minimum: f32, maximum: f32, preferred: f32 };

const presented_ring_count: u32 = 4;

const qos_class_user_interactive: c_uint = 0x21;

/// The display link's target holds its host in this instance variable.
const host_ivar_name = "_gooeyHost";

/// Runs `work(context)` on the main queue, after the current main-queue work finishes.
pub fn dispatchMain(
    context: *anyopaque,
    work: *const fn (context: ?*anyopaque) callconv(.c) void,
) void {
    assert(@intFromPtr(context) != 0);
    dispatch_async_f(@ptrCast(&_dispatch_main_q), context, work);
}

/// Runs `work(context)` on the main queue once `delay_ns` passed.
pub fn dispatchMainAfter(
    delay_ns: u64,
    context: *anyopaque,
    work: *const fn (context: ?*anyopaque) callconv(.c) void,
) void {
    assert(@intFromPtr(context) != 0);
    assert(delay_ns <= std.math.maxInt(i64));
    const dispatch_time_now: u64 = 0;
    const when = dispatch_time(dispatch_time_now, @intCast(delay_ns));
    dispatch_after_f(when, @ptrCast(&_dispatch_main_q), context, work);
}

/// A CADisplayLink and the thread whose run loop it fires on. The link is created on the
/// main thread during initialization and fires `tick:` on its target from the render
/// thread until `stop`.
pub const RenderLoop = struct {
    link: objc.Object,
    thread: ?std.Thread,
    run_loop: std.atomic.Value(?CFRunLoopRef),
    // The main thread owns both the pause state and the one-shot deadline timer.
    paused: bool,
    timer: dispatch.source_t,
    deadline_armed: bool,
    wake: core_window.WakeService,

    pub const thread_stack_bytes = std.Thread.SpawnConfig.default_stack_size;

    /// Creates a display link from `factory` (an `NSView`, or the `CADisplayLink` class)
    /// whose `tick:` runs `tick` with `host` reachable through `hostFromTarget`, then
    /// starts the render thread and waits until the link is scheduled on its run loop.
    pub fn start(
        self: *RenderLoop,
        factory: anytype,
        comptime target_class_name: [:0]const u8,
        wake: core_window.WakeService,
        comptime tick: fn (target: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void,
    ) !void {
        assert(pthread_main_np() != 0);
        assert(@intFromPtr(wake.context) != 0);
        self.thread = null;
        self.run_loop = .init(null);
        self.paused = false;
        self.deadline_armed = false;
        self.wake = wake;
        self.link = try createLink(factory, target_class_name, wake.context, tick);
        errdefer self.link.release();
        self.timer = dispatch.source_create(
            dispatch.SOURCE_TYPE_TIMER,
            0,
            .{ .raw = @bitCast(dispatch.source_timer_flags_t{ .STRICT = true }) },
            dispatch.get_main_queue(),
        ) orelse return error.DeadlineTimerUnavailable;
        errdefer self.timer.as_object().release();
        self.timer.as_object().set_context(self);
        self.timer.set_event_handler(deadlineFired);
        self.timer.set_timer(.FOREVER, dispatch.TIME_FOREVER, 0);
        self.thread = try std.Thread.spawn(.{
            .stack_size = thread_stack_bytes,
            .allocator = null,
        }, renderThreadMain, .{self});
        self.timer.as_object().activate();
        // The render thread publishes its run loop right after scheduling the link, so
        // this wait is bounded by one thread start.
        while (self.run_loop.load(.acquire) == null) std.atomic.spinLoopHint();
        assert(self.thread != null);
    }

    /// Ends the render thread's run loop, joins it, and releases the link.
    pub fn stop(self: *RenderLoop) void {
        assert(pthread_main_np() != 0);
        const thread = self.thread orelse return;
        self.timer.cancel();
        self.timer.as_object().release();
        CFRunLoopStop(self.run_loop.load(.acquire).?);
        thread.join();
        self.thread = null;
        self.link.release();
        assert(self.thread == null);
    }

    /// Stops or restarts the link's callbacks; the thread stays parked in its run loop,
    /// so pausing and resuming neither creates nor frees anything.
    fn setPaused(self: *RenderLoop, paused: bool) void {
        assert(pthread_main_np() != 0);
        assert(self.thread != null);
        if (self.paused == paused) return;
        self.link.msgSend(void, "setPaused:", .{paused});
        self.paused = paused;
        assert(self.link.msgSend(bool, "isPaused", .{}) == paused);
    }

    pub fn park(self: *RenderLoop) void {
        self.setPaused(true);
        self.setDeadline(null);
    }

    /// Only the main thread changes pacing, after it has published or flipped a frame.
    /// A worker/input wake queues a main tick directly, never by unpausing the link.
    pub fn updatePacing(self: *RenderLoop, in_flight: bool, options: struct {
        deadline_ns: ?u64,
        now_ns: u64,
        /// A texture slot demands frames, so the link runs without a frame in flight.
        textures_demanded: bool,
    }) void {
        self.setPaused(!in_flight and !options.textures_demanded);
        // Presentation already wakes the main thread, including when a deadline matures
        // during an in-flight frame. With no frame, wake once at the requested deadline.
        const delay_ns = if (!in_flight) blk: {
            const deadline_ns = options.deadline_ns orelse break :blk null;
            break :blk deadline_ns -| options.now_ns;
        } else null;
        self.setDeadline(delay_ns);
    }

    fn setDeadline(self: *RenderLoop, delay_ns: ?u64) void {
        assert(pthread_main_np() != 0);
        assert(self.thread != null);
        if (delay_ns) |delay| {
            assert(delay <= std.math.maxInt(i64));
            self.timer.set_timer(dispatch.time(.NOW, @intCast(delay)), dispatch.TIME_FOREVER, 0);
            self.deadline_armed = true;
        } else if (self.deadline_armed) {
            self.timer.set_timer(.FOREVER, dispatch.TIME_FOREVER, 0);
            self.deadline_armed = false;
        }
    }

    fn deadlineFired(context: ?*anyopaque) callconv(.c) void {
        const self: *RenderLoop = @ptrCast(@alignCast(context.?));
        assert(pthread_main_np() != 0);
        assert(self.thread != null);
        if (!self.deadline_armed) return;
        self.deadline_armed = false;
        self.wake.wake(self.wake.context);
    }

    pub fn running(self: *const RenderLoop) bool {
        return self.thread != null;
    }

    fn renderThreadMain(self: *RenderLoop) void {
        _ = pthread_set_qos_class_self_np(qos_class_user_interactive, 0);
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const NSRunLoop = objc.getClass("NSRunLoop").?;
        const loop = NSRunLoop.msgSend(objc.Object, "currentRunLoop", .{});
        self.link.msgSend(void, "addToRunLoop:forMode:", .{ loop.value, NSRunLoopCommonModes });
        self.run_loop.store(CFRunLoopGetCurrent(), .release);
        CFRunLoopRun();
        self.link.msgSend(void, "invalidate", .{});
        assert(self.run_loop.load(.acquire) != null);
    }
};

extern "c" fn pthread_main_np() c_int;

/// The host pointer a display-link target was created with; null once cleared.
pub fn hostFromTarget(target: objc.c.id) ?*anyopaque {
    assert(target != null);
    const pointer = objc.Object.fromId(target).getInstanceVariable(host_ivar_name);
    return pointer.value;
}

fn createLink(
    factory: anytype,
    comptime target_class_name: [:0]const u8,
    host: *anyopaque,
    comptime tick: fn (target: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void,
) !objc.Object {
    assert(factory.value != null);
    const NSObject = objc.getClass("NSObject") orelse return error.ClassNotFound;
    const target_class = objc.getClass(target_class_name) orelse blk: {
        const class = objc.allocateClassPair(NSObject, target_class_name) orelse
            return error.ClassNotFound;
        if (!class.addIvar(host_ivar_name)) return error.IvarAddFailed;
        if (!class.addMethod("tick:", tick)) return error.MethodAddFailed;
        objc.registerClassPair(class);
        break :blk class;
    };
    const target = target_class.msgSend(objc.Object, "new", .{});
    const host_id: objc.c.id = @ptrCast(host);
    target.setInstanceVariable(host_ivar_name, objc.Object.fromId(host_id));
    // The link retains its target, so this reference is not needed past creation.
    const link = factory.msgSend(objc.Object, "displayLinkWithTarget:selector:", .{
        target.value,
        objc.sel("tick:").value,
    });
    target.release();
    if (link.value == null) return error.DisplayLinkCreationFailed;
    link.msgSend(void, "setPreferredFrameRateRange:", .{CAFrameRateRange{
        .minimum = 60,
        .maximum = 120,
        .preferred = 120,
    }});
    _ = link.msgSend(objc.Object, "retain", .{});
    return link;
}

/// Draws packed core frames into one window's CAMetalLayer with the shared Metal renderer,
/// and records each frame's presentation time when frame tracing is on.
pub const FramePresenter = struct {
    renderer: *metal.Renderer,
    core: *core_window.Window,
    viewport_clamp_logged: bool,
    presented: if (frame_trace.enabled) PresentedRing else void,
    /// The window's video players; their frames fill its texture slots.
    video: video.Players,
    /// Render thread: what the last drawn frame was drawn with, for re-presenting it.
    last: ?Last,
    /// Render thread: the display time of the tick being drawn, in host seconds.
    target_time_s: f64,
    /// Render thread: slots whose frame changed in the last draw.
    updated_mask: u16,

    const Last = struct { viewport: core_backend.Viewport, clear: records.Color };

    pub const Tick = struct { presented_built: bool, wake_main: bool };

    pub fn init(renderer: *metal.Renderer, core: *core_window.Window) FramePresenter {
        assert(renderer.device.value != null);
        assert(core.presenter == null);
        return .{
            .renderer = renderer,
            .core = core,
            .viewport_clamp_logged = false,
            .presented = if (frame_trace.enabled) .{} else {},
            .video = undefined,
            .last = null,
            .target_time_s = 0,
            .updated_mask = 0,
        };
    }

    /// Creates the window's budgeted video players. Call once the presenter is at its
    /// final address: the players' observers point into it.
    pub fn initVideo(self: *FramePresenter) !void {
        assert(self.core.media.service == null);
        try self.video.init(self.core.media.count_max);
        self.core.media.service = self.video.service();
        assert(self.video.count == self.core.media.count_max);
    }

    /// Releases the drawables the frame trace kept and the video players; call once the
    /// render thread stopped.
    pub fn deinit(self: *FramePresenter) void {
        if (frame_trace.enabled) self.presented.releaseAll();
        self.core.media.service = null;
        self.video.deinit();
    }

    /// Render thread, one display-link callback: presents the built frame when one is in
    /// flight, otherwise re-presents the last one when a slot demanding frames got a new
    /// frame. `link` is the CADisplayLink, whose target timestamp picks video frames.
    pub fn tick(self: *FramePresenter, link: objc.c.id) Tick {
        assert(link != null);
        const core = self.core;
        const in_flight = core.frame_in_flight.load(.acquire);
        if (!in_flight and !core.texture_slots.demanded()) {
            return .{ .presented_built = false, .wake_main = false };
        }
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const start_s = CACurrentMediaTime();
        self.target_time_s = objc.Object.fromId(link).msgSend(f64, "targetTimestamp", .{});
        self.updated_mask = 0;
        if (in_flight) {
            core_tick.presentBuilt(core);
        } else {
            self.presentTextures();
        }
        const once_ended = self.endOnceDemands();
        const elapsed_ns: u64 = @intFromFloat(@max(CACurrentMediaTime() - start_s, 0) * 1e9);
        self.video.noteTick(self.target_time_s, elapsed_ns);
        return .{ .presented_built = in_flight, .wake_main = in_flight or once_ended };
    }

    /// Re-encodes the last packed frame with the slots' new frames. The packed frame is
    /// written only by `presentBuilt` on this thread, and no atlas upload ran since it was
    /// drawn, so it still matches the atlases.
    fn presentTextures(self: *FramePresenter) void {
        const last = self.last orelse return;
        const packed_frame = &self.core.packed_frame;
        const mask = packed_frame.texture_mask;
        if (mask == 0) return;
        self.updated_mask = self.renderer.pullTextures(
            &self.core.texture_slots,
            mask,
            self.video.producer(),
            self.target_time_s,
        );
        if (self.updated_mask == 0) return;
        assert(last.viewport.size_px.width == self.renderer.size_px.width);
        assert(last.viewport.size_px.height == self.renderer.size_px.height);
        self.renderer.draw(packed_frame, last.viewport, last.clear);
    }

    /// Ends each `once` demand whose frame was shown, or that timed out. Returns true
    /// when one ended, so the main thread parks the link.
    fn endOnceDemands(self: *FramePresenter) bool {
        const slots = &self.core.texture_slots;
        assert(slots.count_max <= limits_mod.MAX_TEXTURE_SLOTS);
        var ended = false;
        var index: u8 = 0;
        while (index < slots.count_max) : (index += 1) {
            const shown = self.updated_mask & (@as(u16, 1) << @intCast(index)) != 0;
            if (slots.tickOnce(index, shown)) ended = true;
        }
        return ended;
    }

    pub fn draw(
        self: *FramePresenter,
        packed_frame: *const core_window.PackedFrame,
        frame: *const records.Frame,
        clear: records.Color,
    ) void {
        assert(frame.scale_factor > 0);
        assert(self.core.atlas_consumer_key != 0);
        const renderer = self.renderer;
        const viewport = framebufferViewport(.{
            .width = frame.viewport_width,
            .height = frame.viewport_height,
            .scale_factor = frame.scale_factor,
        }, &renderer.limits.window);
        if (viewport.scale_factor < frame.scale_factor) self.logViewportClamp(frame, viewport);
        const size_px = viewport.size_px;
        if (size_px.width != renderer.size_px.width or size_px.height != renderer.size_px.height) {
            renderer.resize(size_px);
        }
        core_backend.checkCapabilities(renderer.capabilities(), packed_frame);
        const uploads = self.core.resources.atlas_uploads;
        core_backend.uploadPendingAtlases(renderer, uploads, self.core.atlas_consumer_key);
        if (packed_frame.texture_mask != 0) {
            self.updated_mask = renderer.pullTextures(
                &self.core.texture_slots,
                packed_frame.texture_mask,
                self.video.producer(),
                self.target_time_s,
            );
        }
        renderer.draw(packed_frame, viewport, clear);
        self.last = .{ .viewport = viewport, .clear = clear };
        if (frame_trace.enabled) {
            self.presented.push(&self.core.trace, frame.frame_number, renderer.last_drawable);
        }
    }

    fn logViewportClamp(
        self: *FramePresenter,
        frame: *const records.Frame,
        viewport: core_backend.Viewport,
    ) void {
        assert(viewport.scale_factor < frame.scale_factor);
        if (self.viewport_clamp_logged) return;
        self.viewport_clamp_logged = true;
        std.log.warn("core frame {d}: the window exceeds ResourceLimits.window's " ++
            "framebuffer despite its content size cap (full screen?); drawing at scale " ++
            "{d:.2} instead of {d:.2}.", .{
            frame.frame_number,
            viewport.scale_factor,
            frame.scale_factor,
        });
    }
};

/// The drawable size for a window of `logical` points: the scale factor lowers until the
/// framebuffer fits `ResourceLimits.window`, and never rises above the display's.
pub fn framebufferViewport(
    logical: struct { width: f64, height: f64, scale_factor: f64 },
    window_limits: *const limits_mod.WindowLimits,
) core_backend.Viewport {
    assert(logical.scale_factor > 0);
    assert(logical.width >= 0);
    assert(logical.height >= 0);
    const width_max: f64 = @floatFromInt(window_limits.framebuffer_width_max);
    const height_max: f64 = @floatFromInt(window_limits.framebuffer_height_max);
    var scale = logical.scale_factor;
    if (logical.width * scale > width_max) scale = width_max / logical.width;
    if (logical.height * scale > height_max) scale = height_max / logical.height;
    var viewport = core_backend.Viewport.fromLogical(
        @floatCast(logical.width),
        @floatCast(logical.height),
        @floatCast(scale),
    );
    viewport.size_px.width = @min(viewport.size_px.width, window_limits.framebuffer_width_max);
    viewport.size_px.height = @min(viewport.size_px.height, window_limits.framebuffer_height_max);
    assert(viewport.scale_factor <= logical.scale_factor);
    return viewport;
}

const PresentedRing = struct {
    frame_numbers: [presented_ring_count]u64 = @splat(0),
    drawables: [presented_ring_count]?objc.Object = @splat(null),
    next: u32 = 0,

    fn push(
        self: *PresentedRing,
        trace: *frame_trace.State,
        frame_number: u64,
        drawable: ?objc.Object,
    ) void {
        assert(frame_number > 0);
        assert(self.next < presented_ring_count);
        const slot = self.next;
        self.report(trace, slot);
        self.frame_numbers[slot] = frame_number;
        self.drawables[slot] = drawable;
        if (drawable) |kept| _ = kept.msgSend(objc.Object, "retain", .{});
        self.next = (slot + 1) % presented_ring_count;
    }

    fn report(self: *PresentedRing, trace: *frame_trace.State, slot: u32) void {
        const frame_number = self.frame_numbers[slot];
        if (frame_number == 0) return;
        const drawable = self.drawables[slot] orelse {
            frame_trace.notePresented(trace, frame_number, frame_trace.present_dropped);
            return;
        };
        defer drawable.release();
        self.drawables[slot] = null;
        const presented_s = drawable.msgSend(f64, "presentedTime", .{});
        if (presented_s <= 0) {
            frame_trace.notePresented(trace, frame_number, frame_trace.present_dropped);
            return;
        }
        const now_ns = frame_trace.stamp(trace);
        const age_s = @max(CACurrentMediaTime() - presented_s, 0);
        const age_ns: u64 = @intFromFloat(age_s * std.time.ns_per_s);
        assert(age_ns < now_ns);
        frame_trace.notePresented(trace, frame_number, @max(now_ns - age_ns, 2));
    }

    fn releaseAll(self: *PresentedRing) void {
        for (&self.drawables) |*drawable| {
            if (drawable.*) |kept| kept.release();
            drawable.* = null;
        }
    }
};

test "framebufferViewport keeps the scale within the limits and clamps past them" {
    const window_limits = limits_mod.WindowLimits{
        .framebuffer_width_max = 2560,
        .framebuffer_height_max = 1600,
        .count_max = 1,
    };
    const fits = framebufferViewport(.{
        .width = 1280,
        .height = 800,
        .scale_factor = 2,
    }, &window_limits);
    try std.testing.expectEqual(@as(f32, 2), fits.scale_factor);
    try std.testing.expectEqual(@as(u32, 2560), fits.size_px.width);
    try std.testing.expectEqual(@as(u32, 1600), fits.size_px.height);

    const wide = framebufferViewport(.{
        .width = 1281,
        .height = 400,
        .scale_factor = 2,
    }, &window_limits);
    try std.testing.expect(wide.scale_factor < 2);
    try std.testing.expectEqual(@as(u32, 2560), wide.size_px.width);
    try std.testing.expectEqual(@as(u32, 799), wide.size_px.height);

    const tall = framebufferViewport(.{
        .width = 100,
        .height = 1601,
        .scale_factor = 1,
    }, &window_limits);
    try std.testing.expect(tall.size_px.height <= 1600);
    try std.testing.expect(tall.scale_factor < 1);
}
