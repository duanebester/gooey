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

const std = @import("std");
const objc = @import("objc");
const metal = @import("metal/metal.zig");
const core_window = @import("../../core/window.zig");
const core_backend = @import("../../core/backend.zig");
const records = @import("../../core/records.zig");
const frame_trace = @import("../../core/frame_trace.zig");
const packed_mod = @import("../../core/packed_frame.zig");
const limits_mod = @import("../../core/limits.zig");
const core_tick = @import("../../core/tick.zig");
const texture_slots = @import("../../core/texture_slots.zig");
const shader_mod = @import("../../core/shader.zig");
pub const video = @import("video.zig");

const assert = std.debug.assert;
const dispatch = std.c.dispatch;

pub const CFRunLoopRef = *opaque {};
const CFRunLoopSourceRef = *opaque {};
const CFRunLoopMode = *const anyopaque;
const CFRunLoopSourceContext = extern struct {
    version: c_long = 0,
    info: ?*anyopaque = null,
    retain: ?*const anyopaque = null,
    release: ?*const anyopaque = null,
    copy_description: ?*const anyopaque = null,
    equal: ?*const anyopaque = null,
    hash: ?*const anyopaque = null,
    schedule: ?*const anyopaque = null,
    cancel: ?*const anyopaque = null,
    perform: ?*const fn (info: ?*anyopaque) callconv(.c) void = null,
};

extern "c" var kCFRunLoopCommonModes: CFRunLoopMode;
extern "c" fn CFRunLoopGetCurrent() CFRunLoopRef;
extern "c" fn CFRunLoopRun() void;
extern "c" fn CFRunLoopStop(loop: CFRunLoopRef) void;
extern "c" fn CFRunLoopWakeUp(loop: CFRunLoopRef) void;
extern "c" fn CFRunLoopSourceCreate(
    allocator: ?*anyopaque,
    order: c_long,
    context: *CFRunLoopSourceContext,
) ?CFRunLoopSourceRef;
extern "c" fn CFRunLoopAddSource(
    loop: CFRunLoopRef,
    source: CFRunLoopSourceRef,
    mode: CFRunLoopMode,
) void;
extern "c" fn CFRunLoopSourceInvalidate(source: CFRunLoopSourceRef) void;
extern "c" fn CFRunLoopSourceSignal(source: CFRunLoopSourceRef) void;
extern "c" fn CFRelease(cf: *const anyopaque) void;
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

pub const in_flight_stall_ns: u64 = 250 * std.time.ns_per_ms;

pub const texture_stall_poll_ns: u64 = std.time.ns_per_s;

/// The display link keeps running through a pulse wait this short: three frames at 120 Hz
/// cost less than pausing it, arming the timer, and waking both threads. A spinner's 75 ms
/// step and a caret's 500 ms blink sleep; a smooth pulse never does.
pub const pulse_link_wait_ns_max: u64 = 25 * std.time.ns_per_ms;

/// `FramePresenter.pulse_change_ns` for a shown frame without pulses.
const pulse_change_never: u64 = std.math.maxInt(u64);

pub const PacingWatchdog = struct {
    kind: Kind = .none,
    armed_link_ticks: u64 = 0,
    watch_at_ns: u64 = 0,
    app_deadline_ns: ?u64 = null,

    pub const Kind = enum(u8) { none, in_flight, textures };

    pub const Plan = struct {
        link_paused: bool,
        timer_delay_ns: ?u64,
    };

    pub const Action = enum(u8) {
        none,
        wake_main,
        fallback_present,
        poll_stalled_textures,
        check_video_health,
    };

    pub const TimerResult = struct {
        action: Action,
        rearm_delay_ns: ?u64,
    };

    pub const UpdateOptions = struct {
        in_flight: bool,
        textures_demanded: bool,
        /// When the shown frame's pulses next change it, from `pulseChangeNs`; null when it
        /// has none.
        pulse_change_ns: ?u64,
        deadline_ns: ?u64,
        now_ns: u64,
        link_ticks: u64,
    };

    pub fn update(self: *PacingWatchdog, options: UpdateOptions) Plan {
        assert(options.link_ticks >= self.armed_link_ticks);
        self.app_deadline_ns = options.deadline_ns;
        if (options.in_flight) {
            if (self.kind != .in_flight or options.link_ticks != self.armed_link_ticks) {
                self.kind = .in_flight;
                self.armed_link_ticks = options.link_ticks;
                self.watch_at_ns = options.now_ns +| in_flight_stall_ns;
            }
            const delay = self.watch_at_ns -| options.now_ns;
            assert(delay <= in_flight_stall_ns);
            return .{ .link_paused = false, .timer_delay_ns = delay };
        }
        if (options.textures_demanded) {
            if (self.kind != .textures or options.link_ticks != self.armed_link_ticks) {
                self.kind = .textures;
                self.armed_link_ticks = options.link_ticks;
                self.watch_at_ns = options.now_ns +| texture_stall_poll_ns;
            }
            const watch_delay = self.watch_at_ns -| options.now_ns;
            const delay = minDelay(options.deadline_ns, options.now_ns, watch_delay);
            assert(delay <= texture_stall_poll_ns);
            return .{ .link_paused = false, .timer_delay_ns = delay };
        }
        self.kind = .none;
        self.watch_at_ns = 0;
        const delay = if (options.deadline_ns) |deadline| deadline -| options.now_ns else null;
        const change_ns = options.pulse_change_ns orelse
            return .{ .link_paused = true, .timer_delay_ns = delay };
        const wait_ns = change_ns -| options.now_ns;
        if (wait_ns <= pulse_link_wait_ns_max) {
            return .{ .link_paused = false, .timer_delay_ns = delay };
        }
        // Sleep until the change. The timer wakes a main tick, which finds the change due
        // and restarts the link; the link redraws on vsync, or waits while occluded.
        const wake_ns = if (delay) |app_ns| @min(app_ns, wait_ns) else wait_ns;
        assert(wake_ns <= wait_ns);
        return .{ .link_paused = true, .timer_delay_ns = wake_ns };
    }

    pub fn park(self: *PacingWatchdog) void {
        self.kind = .none;
        self.watch_at_ns = 0;
        self.app_deadline_ns = null;
    }

    pub fn onTimer(self: *PacingWatchdog, now_ns: u64, link_ticks: u64) TimerResult {
        assert(link_ticks >= self.armed_link_ticks);
        const app_due = if (self.app_deadline_ns) |deadline| now_ns >= deadline else false;
        const watch_due = self.kind != .none and now_ns >= self.watch_at_ns;
        if (!watch_due) return .{ .action = .wake_main, .rearm_delay_ns = null };
        const stalled = link_ticks == self.armed_link_ticks;
        switch (self.kind) {
            .in_flight => {
                self.kind = .none;
                self.watch_at_ns = 0;
                if (stalled) return .{ .action = .fallback_present, .rearm_delay_ns = null };
                return .{ .action = if (app_due) .wake_main else .none, .rearm_delay_ns = null };
            },
            .textures => {
                self.armed_link_ticks = link_ticks;
                self.watch_at_ns = now_ns +| texture_stall_poll_ns;
                if (app_due) return .{ .action = .wake_main, .rearm_delay_ns = null };
                const rearm = minDelay(self.app_deadline_ns, now_ns, texture_stall_poll_ns);
                assert(rearm <= texture_stall_poll_ns);
                return .{
                    .action = if (stalled) .poll_stalled_textures else .check_video_health,
                    .rearm_delay_ns = rearm,
                };
            },
            .none => unreachable,
        }
    }

    fn minDelay(deadline_ns: ?u64, now_ns: u64, watch_delay_ns: u64) u64 {
        assert(watch_delay_ns <= texture_stall_poll_ns);
        const deadline = deadline_ns orelse return watch_delay_ns;
        return @min(deadline -| now_ns, watch_delay_ns);
    }
};

/// A CADisplayLink and the thread whose run loop it fires on. The link is created on the
/// main thread during initialization and fires `tick:` on its target from the render
/// thread until `stop`.
pub const RenderLoop = struct {
    link: objc.Object,
    wake_source: CFRunLoopSourceRef,
    thread: ?std.Thread,
    run_loop: std.atomic.Value(?CFRunLoopRef),
    link_ticks: std.atomic.Value(u64),
    paused: bool,
    timer: dispatch.source_t,
    deadline_armed: bool,
    watchdog: PacingWatchdog,
    wake: core_window.WakeService,
    now_ns: *const fn (context: *anyopaque) u64,
    on_poll: *const fn (context: *anyopaque, link_stalled: bool) void,

    pub const thread_stack_bytes = std.Thread.SpawnConfig.default_stack_size;

    pub const Callbacks = struct {
        wake: core_window.WakeService,
        now_ns: *const fn (context: *anyopaque) u64,
        on_poll: *const fn (context: *anyopaque, link_stalled: bool) void,
    };

    /// Creates a display link from `factory` (an `NSView`, or the `CADisplayLink` class)
    pub fn start(
        self: *RenderLoop,
        factory: anytype,
        comptime target_class_name: [:0]const u8,
        callbacks: Callbacks,
        comptime tick: fn (target: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void,
        comptime fallback: fn (context: ?*anyopaque) callconv(.c) void,
    ) !void {
        assert(pthread_main_np() != 0);
        assert(@intFromPtr(callbacks.wake.context) != 0);
        self.thread = null;
        self.run_loop = .init(null);
        self.link_ticks = .init(0);
        self.paused = false;
        self.deadline_armed = false;
        self.watchdog = .{};
        self.wake = callbacks.wake;
        self.now_ns = callbacks.now_ns;
        self.on_poll = callbacks.on_poll;
        self.link = try createLink(factory, target_class_name, callbacks.wake.context, tick);
        errdefer self.link.release();
        var source_context: CFRunLoopSourceContext = .{
            .info = callbacks.wake.context,
            .perform = fallback,
        };
        self.wake_source = CFRunLoopSourceCreate(null, 0, &source_context) orelse
            return error.WakeSourceUnavailable;
        errdefer CFRelease(self.wake_source);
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

    pub fn stop(self: *RenderLoop) void {
        assert(pthread_main_np() != 0);
        const thread = self.thread orelse return;
        self.timer.cancel();
        self.timer.as_object().release();
        CFRunLoopStop(self.run_loop.load(.acquire).?);
        thread.join();
        self.thread = null;
        CFRelease(self.wake_source);
        self.link.release();
        assert(self.thread == null);
    }

    pub fn noteLinkTick(self: *RenderLoop) void {
        assert(self.run_loop.load(.acquire) != null);
        const prev = self.link_ticks.fetchAdd(1, .release);
        assert(prev < std.math.maxInt(u64));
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

    pub fn kickAfterWake(self: *RenderLoop) void {
        assert(pthread_main_np() != 0);
        if (self.thread == null) return;
        if (self.paused) return;
        self.link.msgSend(void, "setPaused:", .{true});
        self.link.msgSend(void, "setPaused:", .{false});
        assert(!self.link.msgSend(bool, "isPaused", .{}));
    }

    pub fn park(self: *RenderLoop) void {
        self.watchdog.park();
        self.setPaused(true);
        self.setDeadline(null);
    }

    /// Only the main thread changes pacing, after it has published or flipped a frame.
    /// A worker/input wake queues a main tick directly, never by unpausing the link.
    pub fn updatePacing(self: *RenderLoop, in_flight: bool, options: struct {
        deadline_ns: ?u64,
        now_ns: u64,
        textures_demanded: bool,
        pulse_change_ns: ?u64,
    }) void {
        assert(pthread_main_np() != 0);
        assert(self.thread != null);
        const plan = self.watchdog.update(.{
            .in_flight = in_flight,
            .textures_demanded = options.textures_demanded,
            .pulse_change_ns = options.pulse_change_ns,
            .deadline_ns = options.deadline_ns,
            .now_ns = options.now_ns,
            .link_ticks = self.link_ticks.load(.acquire),
        });
        self.setPaused(plan.link_paused);
        self.setDeadline(plan.timer_delay_ns);
    }

    fn wakeRenderThread(self: *RenderLoop) void {
        assert(pthread_main_np() != 0);
        const loop = self.run_loop.load(.acquire) orelse return;
        CFRunLoopSourceSignal(self.wake_source);
        CFRunLoopWakeUp(loop);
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
        const result = self.watchdog.onTimer(
            self.now_ns(self.wake.context),
            self.link_ticks.load(.acquire),
        );
        if (result.rearm_delay_ns) |delay| self.setDeadline(delay);
        switch (result.action) {
            .none => {},
            .wake_main => self.wake.wake(self.wake.context),
            .fallback_present => self.wakeRenderThread(),
            .poll_stalled_textures => self.on_poll(self.wake.context, true),
            .check_video_health => self.on_poll(self.wake.context, false),
        }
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
        const cf_loop = CFRunLoopGetCurrent();
        CFRunLoopAddSource(cf_loop, self.wake_source, kCFRunLoopCommonModes);
        self.run_loop.store(cf_loop, .release);
        CFRunLoopRun();
        CFRunLoopSourceInvalidate(self.wake_source);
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
    video: video.Players,
    last: ?Last,
    target_time_s: f64,
    /// Core clock at this tick.
    now_ns: u64,
    /// This tick redraws the shown frame's pulses.
    animating: bool,
    /// Core clock at which the pulses next change the shown frame. The render thread writes
    /// it while it owns the packed frame; the main thread reads it to pause the link.
    pulse_change_ns: std.atomic.Value(u64),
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
            .now_ns = 0,
            .animating = false,
            .pulse_change_ns = .init(pulse_change_never),
            .target_time_s = 0,
            .updated_mask = 0,
        };
    }

    pub fn initVideo(self: *FramePresenter) !void {
        assert(self.core.media.service == null);
        try self.video.init(self.core.media.count_max);
        self.core.media.service = self.video.service();
        assert(self.video.count == self.core.media.count_max);
    }

    pub fn deinit(self: *FramePresenter) void {
        if (frame_trace.enabled) self.presented.releaseAll();
        self.core.media.service = null;
        self.video.deinit();
    }

    /// `now_ns` is the core clock.
    pub fn tick(self: *FramePresenter, link: objc.c.id, now_ns: u64) Tick {
        assert(link != null);
        assert(self.core.redraws_pulses);
        const core = self.core;
        const in_flight = core.frame_in_flight.load(.acquire);
        // Without a frame in flight the render thread owns the packed frame.
        const animating = !in_flight and core.packed_frame.pulse_count > 0;
        if (!in_flight and !core.texture_slots.demanded() and !animating) {
            return .{ .presented_built = false, .wake_main = false };
        }
        self.now_ns = now_ns;
        self.animating = animating;
        const target = objc.Object.fromId(link).msgSend(f64, "targetTimestamp", .{});
        return self.tickAt(in_flight, target);
    }

    pub fn tickFallback(self: *FramePresenter, now_ns: u64) Tick {
        assert(self.renderer.device.value != null);
        if (!self.core.frame_in_flight.load(.acquire)) {
            return .{ .presented_built = false, .wake_main = false };
        }
        self.now_ns = now_ns;
        self.animating = false;
        return self.tickAt(true, CACurrentMediaTime());
    }

    fn tickAt(self: *FramePresenter, in_flight: bool, target_time_s: f64) Tick {
        assert(self.renderer.device.value != null);
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const valid_target = std.math.isFinite(target_time_s) and target_time_s > 0;
        self.target_time_s = if (valid_target) target_time_s else CACurrentMediaTime();
        self.updated_mask = 0;
        if (in_flight) {
            core_tick.presentBuilt(self.core);
        } else {
            self.presentTextures();
        }
        const once_ended = self.endOnceDemands();
        const wake_main = in_flight or once_ended or self.linkCanSleep();
        return .{ .presented_built = in_flight, .wake_main = wake_main };
    }

    /// Whether only pulses keep the link running and their next change is far enough away
    /// for the main thread to pause it.
    fn linkCanSleep(self: *const FramePresenter) bool {
        if (!self.animating) return false;
        if (self.core.texture_slots.demanded()) return false;
        const change_ns = self.pulse_change_ns.load(.monotonic);
        assert(change_ns != pulse_change_never);
        return change_ns -| self.now_ns > pulse_link_wait_ns_max;
    }

    /// Redraws the shown frame without a rebuild when a texture slot has a new frame or
    /// the frame's pulsed meshes advance.
    fn presentTextures(self: *FramePresenter) void {
        const last = self.last orelse return;
        const packed_frame = &self.core.packed_frame;
        const mask = packed_frame.texture_mask;
        if (mask != 0) {
            self.updated_mask = self.renderer.pullTextures(
                &self.core.texture_slots,
                mask,
                self.video.producer(),
                self.target_time_s,
            );
        }
        const changed = if (self.animating) blk: {
            assert(packed_frame.pulse_count > 0);
            const advanced = packed_frame.animate(shader_mod.timeSeconds(self.now_ns));
            break :blk advanced or self.renderer.last_drawable == null;
        } else false;
        if (changed or self.updated_mask != 0) {
            assert(last.viewport.size_px.width == self.renderer.size_px.width);
            assert(last.viewport.size_px.height == self.renderer.size_px.height);
            self.renderer.draw(packed_frame, last.viewport, last.clear);
        }
        if (self.animating) self.notePulseChange(packed_frame);
    }

    /// Records when the frame just drawn next changes. A frame that got no drawable is due
    /// now, so the link keeps running until it shows.
    fn notePulseChange(self: *FramePresenter, packed_frame: *const core_window.PackedFrame) void {
        const now_ns = self.now_ns;
        assert(now_ns < pulse_change_never);
        const change_ns = if (packed_frame.pulse_count == 0)
            pulse_change_never
        else if (self.renderer.last_drawable == null)
            now_ns
        else
            now_ns + pulseWaitNs(packed_frame, shader_mod.timeSeconds(now_ns));
        assert(change_ns >= now_ns);
        self.pulse_change_ns.store(change_ns, .release);
    }

    /// When the shown frame's pulses next change it, or null when it has none. The main
    /// thread calls it with no frame in flight.
    pub fn pulseChangeNs(self: *const FramePresenter) ?u64 {
        assert(!self.core.frame_in_flight.load(.acquire));
        const change_ns = self.pulse_change_ns.load(.acquire);
        return if (change_ns == pulse_change_never) null else change_ns;
    }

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
        self.notePulseChange(packed_frame);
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

/// Nanoseconds from `now_s` until the pulses of `packed_frame` next change what it shows.
/// Counted from the time the frame shows, not from now: a step that passed since is due at
/// once, so a main tick between a step and its redraw cannot postpone it.
fn pulseWaitNs(packed_frame: *const core_window.PackedFrame, now_s: f32) u64 {
    assert(packed_frame.pulse_count > 0);
    assert(now_s >= 0);
    const shown_s = packed_frame.shader_time_s;
    // The shader clock wrapped since the frame was built.
    if (now_s < shown_s) return 0;
    const wait_s = packed_frame.secondsToChange(shown_s) - (now_s - shown_s);
    if (wait_s <= 0) return 0;
    const wait_ns: u64 = @intFromFloat(@as(f64, wait_s) * std.time.ns_per_s);
    assert(wait_ns <= @as(u64, packed_mod.pulse_period_ms_max) * std.time.ns_per_ms);
    return wait_ns;
}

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

test "PacingWatchdog parks when paused and fires fallback when an in-flight frame stalls" {
    var watchdog: PacingWatchdog = .{};
    const idle = watchdog.update(.{
        .in_flight = false,
        .pulse_change_ns = null,
        .textures_demanded = false,
        .deadline_ns = null,
        .now_ns = 1_000,
        .link_ticks = 0,
    });
    try std.testing.expect(idle.link_paused);
    try std.testing.expectEqual(@as(?u64, null), idle.timer_delay_ns);

    const frame = watchdog.update(.{
        .in_flight = true,
        .pulse_change_ns = null,
        .textures_demanded = false,
        .deadline_ns = null,
        .now_ns = 2_000,
        .link_ticks = 5,
    });
    try std.testing.expect(!frame.link_paused);
    try std.testing.expectEqual(@as(?u64, in_flight_stall_ns), frame.timer_delay_ns);

    const stalled = watchdog.onTimer(2_000 + in_flight_stall_ns, 5);
    try std.testing.expectEqual(PacingWatchdog.Action.fallback_present, stalled.action);
    try std.testing.expectEqual(@as(?u64, null), stalled.rearm_delay_ns);

    _ = watchdog.update(.{
        .in_flight = true,
        .pulse_change_ns = null,
        .textures_demanded = false,
        .deadline_ns = null,
        .now_ns = 5_000,
        .link_ticks = 5,
    });
    const raced = watchdog.onTimer(5_000 + in_flight_stall_ns, 6);
    try std.testing.expectEqual(PacingWatchdog.Action.none, raced.action);
}

test "PacingWatchdog polls stalled video at 1 Hz, recovers on wake, and respects app deadlines" {
    var watchdog: PacingWatchdog = .{};
    const playing = watchdog.update(.{
        .in_flight = false,
        .pulse_change_ns = null,
        .textures_demanded = true,
        .deadline_ns = null,
        .now_ns = 10_000,
        .link_ticks = 10,
    });
    try std.testing.expect(!playing.link_paused);
    try std.testing.expectEqual(@as(?u64, texture_stall_poll_ns), playing.timer_delay_ns);

    const asleep = watchdog.onTimer(10_000 + texture_stall_poll_ns, 10);
    try std.testing.expectEqual(PacingWatchdog.Action.poll_stalled_textures, asleep.action);
    try std.testing.expectEqual(@as(?u64, texture_stall_poll_ns), asleep.rearm_delay_ns);

    const awake = watchdog.onTimer(10_000 + 2 * texture_stall_poll_ns, 70);
    try std.testing.expectEqual(PacingWatchdog.Action.check_video_health, awake.action);
    try std.testing.expectEqual(@as(?u64, texture_stall_poll_ns), awake.rearm_delay_ns);

    const with_deadline = watchdog.update(.{
        .in_flight = false,
        .pulse_change_ns = null,
        .textures_demanded = true,
        .deadline_ns = 10_000 + 2 * texture_stall_poll_ns + 50 * std.time.ns_per_ms,
        .now_ns = 10_000 + 2 * texture_stall_poll_ns,
        .link_ticks = 71,
    });
    try std.testing.expectEqual(@as(?u64, 50 * std.time.ns_per_ms), with_deadline.timer_delay_ns);
    const early = watchdog.onTimer(
        10_000 + 2 * texture_stall_poll_ns + 50 * std.time.ns_per_ms,
        71,
    );
    try std.testing.expectEqual(PacingWatchdog.Action.wake_main, early.action);

    const paused = watchdog.update(.{
        .in_flight = false,
        .pulse_change_ns = null,
        .textures_demanded = false,
        .deadline_ns = null,
        .now_ns = 10_000 + 3 * texture_stall_poll_ns,
        .link_ticks = 71,
    });
    try std.testing.expect(paused.link_paused);
    try std.testing.expectEqual(@as(?u64, null), paused.timer_delay_ns);
}

// Pulses pause the link only through a long wait, and the timer wakes for whichever comes
// first, the pulse or the app's deadline. An overdue change must run the link, not sleep:
// a main tick that lands between a step and its redraw would otherwise skip the step.
test "PacingWatchdog sleeps between pulse changes and runs the link when one is due" {
    const ms = std.time.ns_per_ms;
    const now_ns = 10_000 * ms;
    const cases = [_]struct {
        change_ns: u64,
        deadline_ns: ?u64 = null,
        paused: bool,
        timer_ns: ?u64,
    }{
        .{ .change_ns = now_ns + 500 * ms, .paused = true, .timer_ns = 500 * ms },
        .{
            .change_ns = now_ns + 500 * ms,
            .deadline_ns = now_ns + 200 * ms,
            .paused = true,
            .timer_ns = 200 * ms,
        },
        .{
            .change_ns = now_ns + 75 * ms,
            .deadline_ns = now_ns + 200 * ms,
            .paused = true,
            .timer_ns = 75 * ms,
        },
        .{
            .change_ns = now_ns + pulse_link_wait_ns_max + 1,
            .paused = true,
            .timer_ns = pulse_link_wait_ns_max + 1,
        },
        .{ .change_ns = now_ns + pulse_link_wait_ns_max, .paused = false, .timer_ns = null },
        .{ .change_ns = now_ns, .paused = false, .timer_ns = null },
        .{
            .change_ns = now_ns - ms,
            .deadline_ns = now_ns + 200 * ms,
            .paused = false,
            .timer_ns = 200 * ms,
        },
    };
    for (cases) |case| {
        var watchdog: PacingWatchdog = .{};
        const plan = watchdog.update(.{
            .in_flight = false,
            .textures_demanded = false,
            .pulse_change_ns = case.change_ns,
            .deadline_ns = case.deadline_ns,
            .now_ns = now_ns,
            .link_ticks = 3,
        });
        try std.testing.expectEqual(case.paused, plan.link_paused);
        try std.testing.expectEqual(case.timer_ns, plan.timer_delay_ns);
        // The timer that ends the sleep wakes a main tick, which updates the plan.
        const fired = watchdog.onTimer(now_ns + 500 * ms, 3);
        try std.testing.expectEqual(PacingWatchdog.Action.wake_main, fired.action);
    }
}

// The wait counts from the time the frame shows. Counted from now, a main tick just after
// the caret's 500 ms step would sleep to the 1,000 ms one and drop a blink.
test "pulseWaitNs reports a step that passed since the frame was shown as due" {
    var frame: core_window.PackedFrame = undefined;
    try frame.initInPlace(&.{
        .paint = limits_mod.PaintLimits.nano,
        .paint_record_count_max = 8,
    });
    defer frame.deinit();
    frame.pulses[0] = .{
        .pulse = .{ .period_ms = 1_000, .phase = 0, .depth = 1, .steps = 2, .square = true },
        .mesh = 0,
        .alpha = 1,
        .bounds = .{ 0, 0, 1, 1 },
    };
    frame.mesh_count = 1;
    frame.pulse_count = 1;
    defer {
        frame.mesh_count = 0;
        frame.pulse_count = 0;
    }
    const ms: f64 = std.time.ns_per_ms;
    frame.shader_time_s = 0.1;
    const cases = [_]struct { now_s: f32, wait_ms: f64 }{
        .{ .now_s = 0.1, .wait_ms = 400 },
        .{ .now_s = 0.45, .wait_ms = 50 },
        .{ .now_s = 0.51, .wait_ms = 0 },
        .{ .now_s = 1.2, .wait_ms = 0 },
        // The shader clock wrapped since the frame was built.
        .{ .now_s = 0.05, .wait_ms = 0 },
    };
    for (cases) |case| {
        const wait_ns: f64 = @floatFromInt(pulseWaitNs(&frame, case.now_s));
        try std.testing.expectApproxEqAbs(case.wait_ms, wait_ns / ms, 0.01);
    }
}
