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

/// How long an in-flight frame waits for a display-link tick before a fallback tick runs
/// on the render thread: long enough to never fire during a slow 60 Hz frame, short enough
/// that a hidden window or sleeping display does not wedge `frame_in_flight` or close.
pub const in_flight_stall_ns: u64 = 250 * std.time.ns_per_ms;

/// Poll period while a texture slot demands frames (e.g. a playing video) and the display
/// link is silent or producing no frames: 1 Hz keeps playback status current and detects a
/// wedged player without waking the GPU while asleep.
pub const texture_stall_poll_ns: u64 = std.time.ns_per_s;

/// Main-thread pacing policy for `RenderLoop`. Decides whether the display link should
/// run, when the precreated dispatch timer should fire, and what to do if the display link
/// stops ticking (display sleep, minimized window, or off-display window).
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
        return .{ .link_paused = true, .timer_delay_ns = delay };
    }

    pub fn park(self: *PacingWatchdog) void {
        self.kind = .none;
        self.watch_at_ns = 0;
        self.app_deadline_ns = null;
        assert(self.kind == .none);
        assert(self.app_deadline_ns == null);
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
    // The main thread owns pause state, the one-shot timer, and the stall watchdog.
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
    /// whose `tick:` runs `tick` with `host` reachable through `hostFromTarget`, plus a
    /// precreated run-loop source for stalled-link fallback ticks, then starts the render
    /// thread and waits until both are scheduled on its run loop.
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

    /// Ends the render thread's run loop, joins it, and releases the link and wake source.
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

    /// Render thread: marks that the display link fired, so the watchdog sees it is alive.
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

    /// Main thread, after display wake or window return: toggles an active display link so
    /// AppKit does not leave it silently suspended across sleep/wake.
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
        /// A texture slot demands frames, so the link runs without a frame in flight.
        textures_demanded: bool,
    }) void {
        assert(pthread_main_np() != 0);
        assert(self.thread != null);
        const plan = self.watchdog.update(.{
            .in_flight = in_flight,
            .textures_demanded = options.textures_demanded,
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
        const target = objc.Object.fromId(link).msgSend(f64, "targetTimestamp", .{});
        return self.tickAt(in_flight, target);
    }

    /// Render thread, fallback wake when the display link stopped ticking (display sleep
    /// or hidden window): presents only a built frame in flight so `frame_in_flight`,
    /// deadlines, and window close never wedge. Does not re-present textures into a
    /// sleeping display.
    pub fn tickFallback(self: *FramePresenter) Tick {
        assert(self.renderer.device.value != null);
        if (!self.core.frame_in_flight.load(.acquire)) {
            return .{ .presented_built = false, .wake_main = false };
        }
        return self.tickAt(true, CACurrentMediaTime());
    }

    fn tickAt(self: *FramePresenter, in_flight: bool, target_time_s: f64) Tick {
        assert(self.renderer.device.value != null);
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const start_s = CACurrentMediaTime();
        const valid_target = std.math.isFinite(target_time_s) and target_time_s > 0;
        self.target_time_s = if (valid_target) target_time_s else start_s;
        self.updated_mask = 0;
        if (in_flight) {
            core_tick.presentBuilt(self.core);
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

test "PacingWatchdog parks when paused and fires fallback when an in-flight frame stalls" {
    // Models a window going through normal play, display sleep mid-frame, fallback
    // recovery, and pausing back to zero timer wakeups.
    var watchdog: PacingWatchdog = .{};
    const idle = watchdog.update(.{
        .in_flight = false,
        .textures_demanded = false,
        .deadline_ns = null,
        .now_ns = 1_000,
        .link_ticks = 0,
    });
    try std.testing.expect(idle.link_paused);
    try std.testing.expectEqual(@as(?u64, null), idle.timer_delay_ns);

    const frame = watchdog.update(.{
        .in_flight = true,
        .textures_demanded = false,
        .deadline_ns = null,
        .now_ns = 2_000,
        .link_ticks = 5,
    });
    try std.testing.expect(!frame.link_paused);
    try std.testing.expectEqual(@as(?u64, in_flight_stall_ns), frame.timer_delay_ns);

    // One nanosecond before timeout is not a stall yet; at timeout with unchanged ticks
    // it fires fallback_present so frame_in_flight cannot wedge during display sleep.
    const stalled = watchdog.onTimer(2_000 + in_flight_stall_ns, 5);
    try std.testing.expectEqual(PacingWatchdog.Action.fallback_present, stalled.action);
    try std.testing.expectEqual(@as(?u64, null), stalled.rearm_delay_ns);

    // If the display link ticked before the timer raced in, no fallback runs.
    _ = watchdog.update(.{
        .in_flight = true,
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
        .textures_demanded = true,
        .deadline_ns = null,
        .now_ns = 10_000,
        .link_ticks = 10,
    });
    try std.testing.expect(!playing.link_paused);
    try std.testing.expectEqual(@as(?u64, texture_stall_poll_ns), playing.timer_delay_ns);

    // Display asleep: link_ticks stayed 10, so the 1 Hz poll triggers and re-arms at 1 Hz.
    const asleep = watchdog.onTimer(10_000 + texture_stall_poll_ns, 10);
    try std.testing.expectEqual(PacingWatchdog.Action.poll_stalled_textures, asleep.action);
    try std.testing.expectEqual(@as(?u64, texture_stall_poll_ns), asleep.rearm_delay_ns);

    // Display wakes: link_ticks advances, so the next check is healthy video health only.
    const awake = watchdog.onTimer(10_000 + 2 * texture_stall_poll_ns, 70);
    try std.testing.expectEqual(PacingWatchdog.Action.check_video_health, awake.action);
    try std.testing.expectEqual(@as(?u64, texture_stall_poll_ns), awake.rearm_delay_ns);

    // An earlier app deadline fires wake_main without falsely treating the link as stalled.
    const with_deadline = watchdog.update(.{
        .in_flight = false,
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

    // Pausing video parks both link and timer again.
    const paused = watchdog.update(.{
        .in_flight = false,
        .textures_demanded = false,
        .deadline_ns = null,
        .now_ns = 10_000 + 3 * texture_stall_poll_ns,
        .link_ticks = 71,
    });
    try std.testing.expect(paused.link_paused);
    try std.testing.expectEqual(@as(?u64, null), paused.timer_delay_ns);
}
