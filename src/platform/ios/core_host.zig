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
//! iOS has one window: no window service is bound, so `effects.openWindow` fails fast in
//! the core as on the other single-window platforms. Lifecycle, rotation, touch, insets,
//! text input, clipboard, and accessibility bind to `Host` and `Window` as later services.

const std = @import("std");
const objc = @import("objc");
const platform_mod = @import("platform.zig");
const window_mod = @import("window.zig");
const metal_host = @import("../macos/metal_host.zig");
const core_window = @import("../../core/window.zig");
const core_tick = @import("../../core/tick.zig");
const records = @import("../../core/records.zig");

const assert = std.debug.assert;

const IosPlatform = platform_mod.IosPlatform;
const PlatformWindow = window_mod.Window;

pub fn run(comptime App: type, app: *App, backing: std.mem.Allocator, io: std.Io) !void {
    app.beginInit(backing);
    assert(app.guard.lifecycle == .initializing);
    const Launch = LaunchFor(App);
    var launch: Launch = .{ .app = app, .io = io };
    try IosPlatform.run(.{ .context = &launch, .connect = Launch.connect });
}

/// What `run` hands to the scene delegate: the app and the steps that finish initializing
/// it once the window scene exists.
fn LaunchFor(comptime App: type) type {
    return struct {
        app: *App,
        io: std.Io,

        const Self = @This();

        fn connect(context: *anyopaque, scene: objc.Object) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.app.guard.lifecycle == .initializing);
            // An initialization failure leaves no app to run; report it and stop.
            const host = self.initialize(scene) catch |err| std.debug.panic(
                "gooey iOS host: initialization failed: {t}",
                .{err},
            );
            self.app.finishInit();
            assert(self.app.guard.lifecycle == .running);
            host.scheduleTick();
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
    quit_ignored_logged: bool,

    pub const Options = struct {
        window: *PlatformWindow,
        core: *core_window.Window,
        app: *anyopaque,
        tick_main: *const fn (app: *anyopaque, now_ns: u64) void,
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
        self.quit_ignored_logged = false;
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
        assert(self.core.presenter != null);
    }

    fn unbindCore(self: *Host) void {
        assert(!self.render.running());
        assert(self.core.atlas_consumer_key == @intFromPtr(self.window));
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

    fn nowNs(self: *const Host) u64 {
        const elapsed = self.start.durationTo(std.Io.Timestamp.now(self.io, .awake));
        const ns = elapsed.toNanoseconds();
        assert(ns >= 0);
        return @intCast(ns);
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
    if (!host.core.frame_in_flight.load(.acquire)) {
        const deadline = host.render_deadline_ns.load(.acquire);
        if (deadline == core_window.deadline_none) return;
        if (host.nowNs() >= deadline) host.scheduleTick();
        return;
    }
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    core_tick.presentBuilt(host.core);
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
    assert(host.core.atlas_consumer_key == @intFromPtr(host.window));
    host.frame_presenter.draw(packed_frame, frame, clear);
}
