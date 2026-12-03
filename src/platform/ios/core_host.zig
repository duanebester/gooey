//! Drives Gooey's core on iOS the way `macos/core_host.zig` does on macOS: ticks run on the
//! main queue, a CADisplayLink on a render thread presents built frames, and the shared
//! Metal renderer draws them into the window's CAMetalLayer (see `macos/metal_host.zig`).
//!
//! Initialization boundary. `UIApplicationMain` owns the main thread and never returns, and
//! UIKit provides the window scene only from inside it. Initialization therefore spans
//! `run` (the lifecycle guard starts) and the scene delegate's
//! `scene:willConnectToSession:options:` callback, which creates the window, renderer,
//! core, and host, then ends initialization. UIKit runs that callback before it delivers
//! any event, and the display link and first tick are scheduled at its end, so no frame
//! work runs before the boundary and every later path uses storage reserved by then.
//!
//! Lifecycle. iOS ends an app that commits GPU work in the background. When the scene
//! leaves the foreground the host closes the render gate, pauses the display link, waits
//! out any present in progress, and waits until the GPU scheduled every committed frame.
//! Core keeps ticking on the main queue (handlers, timers, jobs) and may build one frame,
//! which waits unpresented. Returning to the foreground opens the gate, resumes the link,
//! and requests a fresh frame. Nothing is created or freed across the transition.
//!
//! Input. Touches reach core as `touch_*` events in points with ids from `TouchTable`;
//! layout passes (rotation, size, scale, safe area) reach it as window events. iOS has one
//! window: no window service is bound, so `effects.openWindow` fails fast in the core.

const std = @import("std");
const objc = @import("objc");
const platform_mod = @import("platform.zig");
const window_mod = @import("window.zig");
const touch_mod = @import("touch.zig");
const uikit = @import("uikit.zig");
const play = @import("play.zig");
const metal_host = @import("../macos/metal_host.zig");
const core_window = @import("../../core/window.zig");
const core_tick = @import("../../core/tick.zig");
const element = @import("../../core/element.zig");
const records = @import("../../core/records.zig");
const input = @import("../../input/events.zig");

const assert = std.debug.assert;

const IosPlatform = platform_mod.IosPlatform;
const PlatformWindow = window_mod.Window;

/// UIKit reports at most a handful of touches per call; this bounds one enumeration.
const touch_enumeration_count_max: u32 = 64;
const touch_batch_count: u32 = 16;

pub fn run(comptime App: type, app: *App, backing: std.mem.Allocator, io: std.Io) !void {
    app.beginInit(backing);
    assert(app.guard.lifecycle == .initializing);
    const Launch = LaunchFor(App);
    // `run` never returns while the app runs, so this frame outlives every callback.
    var launch: Launch = .{ .app = app, .io = io, .host = null };
    try IosPlatform.run(.{
        .context = &launch,
        .connect = Launch.connect,
        .background = Launch.background,
        .foreground = Launch.foreground,
    });
}

/// What `run` hands to the scene delegate: the app and the steps that finish initializing
/// it once the window scene exists, then the host the lifecycle callbacks reach.
fn LaunchFor(comptime App: type) type {
    return struct {
        app: *App,
        io: std.Io,
        host: ?*Host,

        const Self = @This();

        fn connect(context: *anyopaque, scene: objc.Object) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.app.guard.lifecycle == .initializing);
            assert(self.host == null);
            // An initialization failure leaves no app to run; report it and stop.
            const host = self.initialize(scene) catch |err| std.debug.panic(
                "gooey iOS host: initialization failed: {t}",
                .{err},
            );
            self.app.finishInit();
            assert(self.app.guard.lifecycle == .running);
            self.host = host;
            host.scheduleTick();
            if (play.enabled) host.player.start();
        }

        fn background(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.host.?.enterBackground();
        }

        fn foreground(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.host.?.enterForeground();
        }

        /// Everything the app keeps for its lifetime. UIKit ends the process without
        /// returning, so these are never freed after initialization succeeds.
        fn initialize(self: *Self, scene: objc.Object) !*Host {
            const app = self.app;
            const gpa = app.guard.allocator();
            const window = try PlatformWindow.init(gpa, scene, &.{
                .limits = App.limits_reserved,
                .shaders = App.shaders,
            });
            errdefer window.deinit();

            try app.initCore(self.io, @floatCast(window.scale_factor));
            errdefer app.deinit();

            const host = try gpa.create(Host);
            errdefer gpa.destroy(host);
            try host.initInPlace(.{
                .window = window,
                .core = &app.window,
                .app = app,
                .tick_main = App.tickMainErased,
                .touch_count_max = App.limits_reserved.events.touch_count_max,
                .io = self.io,
            });
            assert(host.render.running());
            return host;
        }
    };
}

pub const Host = struct {
    window: *PlatformWindow,
    core: *core_window.Window,
    app: *anyopaque,
    tick_main: *const fn (app: *anyopaque, now_ns: u64) void,
    io: std.Io,
    start: std.Io.Timestamp,
    render: metal_host.RenderLoop,
    frame_presenter: metal_host.FramePresenter,
    tick_scheduled: std.atomic.Value(bool),
    render_deadline_ns: std.atomic.Value(u64),
    /// Open while the scene is in the foreground; the render thread presents only then.
    foreground: std.atomic.Value(bool),
    /// The render thread is inside a display-link callback that may present.
    presenting: std.atomic.Value(bool),
    presented_count: std.atomic.Value(u64),
    touches: touch_mod.TouchTable,
    safe_area: element.Edges,
    quit_ignored_logged: bool,
    player: if (play.enabled) play.Player else void,

    pub const Options = struct {
        window: *PlatformWindow,
        core: *core_window.Window,
        app: *anyopaque,
        tick_main: *const fn (app: *anyopaque, now_ns: u64) void,
        touch_count_max: u32,
        io: std.Io,
    };

    pub fn initInPlace(self: *Host, options: Options) !void {
        assert(options.core.presenter == null);
        assert(options.window.size.width >= 1);
        self.window = options.window;
        self.core = options.core;
        self.app = options.app;
        self.tick_main = options.tick_main;
        self.io = options.io;
        self.start = std.Io.Timestamp.now(options.io, .awake);
        self.frame_presenter = .init(&options.window.renderer, options.core);
        self.tick_scheduled = .init(false);
        self.render_deadline_ns = .init(core_window.deadline_none);
        self.foreground = .init(true);
        self.presenting = .init(false);
        self.presented_count = .init(0);
        self.touches = .init(options.touch_count_max);
        self.safe_area = .zero;
        self.quit_ignored_logged = false;
        if (play.enabled) self.player.initInPlace(playSink(self));
        self.bindCore();
        errdefer self.unbindCore();
        const CADisplayLink = objc.getClass("CADisplayLink") orelse return error.ClassNotFound;
        try self.render.start(CADisplayLink, "GooeyIOSTickTarget", self, displayLinkTick);
        assert(self.render.running());
    }

    fn bindCore(self: *Host) void {
        assert(self.core.phase == .idle);
        const key = @intFromPtr(self.window);
        self.core.resources.registerAtlasConsumer(key);
        self.core.atlas_consumer_key = key;
        self.core.presenter = .{ .context = self, .draw = draw };
        self.core.bindWake(.{ .context = self, .wake = scheduleTickErased });
        self.core.bindScreenReader(null, null);
        self.core.bindViewport(.{
            .width = @floatCast(self.window.size.width),
            .height = @floatCast(self.window.size.height),
            .scale_factor = @floatCast(self.window.scale_factor),
        });
        IosPlatform.bindView(.{ .context = self, .touches = onTouches, .layout = onLayout });
        assert(self.core.presenter != null);
    }

    fn unbindCore(self: *Host) void {
        assert(!self.render.running());
        assert(self.core.atlas_consumer_key == @intFromPtr(self.window));
        IosPlatform.bindView(null);
        self.core.resources.unregisterAtlasConsumer(self.core.atlas_consumer_key);
        self.core.presenter = null;
        self.core.bindWake(null);
        self.core.unbindScreenReader();
    }

    pub fn scheduleTick(self: *Host) void {
        if (self.tick_scheduled.swap(true, .acq_rel)) return;
        metal_host.dispatchMain(self, mainTick);
    }

    fn scheduleTickErased(context: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(context));
        self.scheduleTick();
    }

    pub fn nowNs(self: *const Host) u64 {
        const elapsed = self.start.durationTo(std.Io.Timestamp.now(self.io, .awake));
        const ns = elapsed.toNanoseconds();
        assert(ns >= 0);
        return @intCast(ns);
    }

    /// Closes the render gate before returning, so UIKit's background transition finds no
    /// GPU work in progress or pending submission.
    fn enterBackground(self: *Host) void {
        if (!self.foreground.load(.seq_cst)) return;
        self.foreground.store(false, .seq_cst);
        self.render.setPaused(true);
        // A callback that saw the gate open finishes one present; later ones return at
        // the gate. The wait is bounded by one `presentBuilt`.
        while (self.presenting.load(.seq_cst)) std.atomic.spinLoopHint();
        self.window.renderer.waitUntilScheduled();
        std.log.info("iOS host: background at core frame {d}; {d} frames presented; " ++
            "display link paused, GPU work scheduled", .{
            self.core.frame_number,
            self.presented_count.load(.acquire),
        });
        assert(!self.presenting.load(.seq_cst));
    }

    fn enterForeground(self: *Host) void {
        if (self.foreground.load(.seq_cst)) return;
        std.log.info("iOS host: foreground at core frame {d}; {d} frames presented; " ++
            "display link resumed", .{
            self.core.frame_number,
            self.presented_count.load(.acquire),
        });
        self.foreground.store(true, .seq_cst);
        self.render.setPaused(false);
        assert(self.core.phase == .idle);
        self.core.render_requested = true;
        self.scheduleTick();
    }

    /// Delivers a layout pass's changes: a new size or scale as a resize, new insets as a
    /// safe-area event. Rotation arrives this way.
    fn applyLayout(self: *Host, layout: PlatformWindow.Layout) void {
        assert(layout.scale_factor >= 1);
        if (layout.size.width < 1 or layout.size.height < 1) return;
        const window = self.window;
        const same_size = std.meta.eql(layout.size, window.size);
        if (!same_size or layout.scale_factor != window.scale_factor) {
            window.applySize(layout.size, layout.scale_factor);
            self.core.queue.push(.{ .window = .{ .resized = .{
                .width = @floatCast(layout.size.width),
                .height = @floatCast(layout.size.height),
                .scale_factor = @floatCast(layout.scale_factor),
            } } });
        }
        if (!std.meta.eql(layout.safe_area, self.safe_area)) {
            self.safe_area = layout.safe_area;
            self.core.queue.push(.{ .window = .{ .safe_area = layout.safe_area } });
        }
        self.scheduleTick();
        assert(std.meta.eql(self.safe_area, layout.safe_area));
    }

    /// A finger goes down, moves, or lifts at `position` (points). `key` identifies the
    /// finger for its lifetime: a `UITouch` address, or a replay script's synthetic key.
    pub fn touch(self: *Host, phase: platform_mod.TouchPhase, key: usize, event: Point) void {
        assert(key != 0);
        assert(phase != .cancelled);
        const id = switch (phase) {
            .began => self.touches.claim(key, self.core.frame_number),
            .moved => self.touches.find(key) orelse return,
            .ended => self.touches.release(key) orelse return,
            .cancelled => unreachable,
        };
        const touch_event: input.TouchEvent = .{
            .position = .{ .x = event.x, .y = event.y },
            .id = id,
            .time_ns = event.time_ns,
        };
        self.core.queue.push(.{ .input = switch (phase) {
            .began => .{ .touch_down = touch_event },
            .moved => .{ .touch_moved = touch_event },
            .ended => .{ .touch_up = touch_event },
            .cancelled => unreachable,
        } });
        self.scheduleTick();
    }

    /// The system took the touches, such as for a system gesture: core cancels whatever
    /// the fingers were doing, and the table forgets every finger.
    pub fn cancelTouches(self: *Host) void {
        if (self.touches.count == 0) return;
        self.touches.clear();
        self.core.queue.push(.{ .input = .touch_cancelled });
        self.scheduleTick();
        assert(self.touches.count == 0);
    }

    /// iOS apps do not end themselves: the system terminates them. A quit request is
    /// reported once and otherwise has no effect.
    fn ignoreQuit(self: *Host) void {
        assert(self.core.quit_requested);
        if (self.quit_ignored_logged) return;
        self.quit_ignored_logged = true;
        std.log.warn("core frame {d}: iOS apps do not quit themselves; the quit request " ++
            "is ignored.", .{self.core.frame_number});
    }
};

/// A touch's position in window points and its time on the host's clock.
pub const Point = struct { x: f64, y: f64, time_ns: u64 };

fn onLayout(context: *anyopaque) void {
    const host: *Host = @ptrCast(@alignCast(context));
    host.applyLayout(host.window.readLayout());
}

fn onTouches(context: *anyopaque, phase: platform_mod.TouchPhase, touches: objc.Object) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(touches.value != null);
    if (phase == .cancelled) {
        host.cancelTouches();
        return;
    }
    var state = std.mem.zeroes(uikit.NSFastEnumerationState);
    var batch: [touch_batch_count]objc.c.id = @splat(null);
    var seen: u32 = 0;
    while (seen < touch_enumeration_count_max) {
        const count = touches.msgSend(c_ulong, "countByEnumeratingWithState:objects:count:", .{
            &state,
            &batch,
            @as(c_ulong, touch_batch_count),
        });
        if (count == 0) break;
        assert(count <= touch_batch_count);
        for (state.items_ptr.?[0..count]) |item| forwardTouch(host, phase, item);
        seen += @intCast(count);
    } else std.debug.panic("iOS host: a touch set held more than {d} touches", .{
        touch_enumeration_count_max,
    });
}

fn forwardTouch(host: *Host, phase: platform_mod.TouchPhase, item: objc.c.id) void {
    assert(item != null);
    const ui_touch = objc.Object.fromId(item);
    const view = host.window.view.value;
    const location = ui_touch.msgSend(uikit.CGPoint, "locationInView:", .{view});
    const timestamp_s = ui_touch.msgSend(f64, "timestamp", .{});
    assert(timestamp_s >= 0);
    host.touch(phase, @intFromPtr(item), .{
        .x = location.x,
        .y = location.y,
        .time_ns = @intFromFloat(timestamp_s * std.time.ns_per_s),
    });
}

fn mainTick(context: ?*anyopaque) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(context.?));
    host.tick_scheduled.store(false, .release);
    if (host.core.phase != .idle) return;
    host.tick_main(host.app, host.nowNs());
    assert(host.core.phase == .idle);
    host.render_deadline_ns.store(host.core.render_deadline_ns, .release);
    if (host.core.quit_requested) host.ignoreQuit();
    const in_flight = host.core.frame_in_flight.load(.acquire);
    const pending = host.core.render_requested or host.core.queue.count > 0;
    if (pending and !in_flight) host.scheduleTick();
}

fn displayLinkTick(target: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(metal_host.hostFromTarget(target) orelse return));
    // Announce the callback before reading the gate, and the background transition closes
    // the gate before reading this flag, so one of them always sees the other.
    host.presenting.store(true, .seq_cst);
    defer host.presenting.store(false, .seq_cst);
    if (!host.foreground.load(.seq_cst)) return;
    if (!host.core.frame_in_flight.load(.acquire)) {
        const deadline = host.render_deadline_ns.load(.acquire);
        if (deadline == core_window.deadline_none) return;
        if (host.nowNs() >= deadline) host.scheduleTick();
        return;
    }
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    core_tick.presentBuilt(host.core);
    _ = host.presented_count.fetchAdd(1, .release);
    host.scheduleTick();
}

fn draw(
    context: *anyopaque,
    packed_frame: *const core_window.PackedFrame,
    frame: *const records.Frame,
    clear: records.Color,
) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(frame.scale_factor > 0);
    assert(host.foreground.load(.seq_cst));
    host.frame_presenter.draw(packed_frame, frame, clear);
}

fn playSink(host: *Host) play.Sink {
    return .{ .context = host, .touch = playTouch, .rotate = playRotate };
}

fn playTouch(
    context: *anyopaque,
    phase: platform_mod.TouchPhase,
    key: usize,
    x: f64,
    y: f64,
) void {
    const host: *Host = @ptrCast(@alignCast(context));
    host.touch(phase, key, .{ .x = x, .y = y, .time_ns = host.nowNs() });
}

fn playRotate(context: *anyopaque, landscape: bool) void {
    const host: *Host = @ptrCast(@alignCast(context));
    host.window.requestOrientation(if (landscape)
        uikit.orientation_mask_landscape_right
    else
        uikit.orientation_mask_portrait);
}
