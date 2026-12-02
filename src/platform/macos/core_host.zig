const std = @import("std");
const objc = @import("objc");
const platform_mod = @import("platform.zig");
const window_mod = @import("window.zig");
const interface = @import("../interface.zig");
const file_dialog = @import("file_dialog.zig");
const clipboard = @import("clipboard.zig");
const appkit = @import("appkit.zig");
const core_window = @import("../../core/window.zig");
const core_backend = @import("../../core/backend.zig");
const core_element = @import("../../core/element.zig");
const core_tick = @import("../../core/tick.zig");
const core_router = @import("../../core/router.zig");
const core_events = @import("../../core/events.zig");
const core_handler = @import("../../core/handler.zig");
const records = @import("../../core/records.zig");
const frame_trace = @import("../../core/frame_trace.zig");
const limits_mod = @import("../../core/limits.zig");
const app_mod = @import("../../core/app.zig");

const assert = std.debug.assert;

const MacPlatform = platform_mod.MacPlatform;
const PlatformWindow = window_mod.Window;
const Outcome = core_events.Completion.Outcome;

const CFRunLoopRef = *opaque {};
extern "c" fn CFRunLoopGetCurrent() CFRunLoopRef;
extern "c" fn CFRunLoopRun() void;
extern "c" fn CFRunLoopStop(loop: CFRunLoopRef) void;
extern "c" fn pthread_set_qos_class_self_np(qos: c_uint, relative_priority: c_int) c_int;
extern "c" fn dispatch_async_f(
    queue: *anyopaque,
    context: ?*anyopaque,
    work: *const fn (context: ?*anyopaque) callconv(.c) void,
) void;
extern "c" var _dispatch_main_q: u8;
extern "c" var NSRunLoopCommonModes: objc.c.id;
extern "c" fn CACurrentMediaTime() f64;

const CAFrameRateRange = extern struct { minimum: f32, maximum: f32, preferred: f32 };

const presented_ring_count: u32 = 4;

const qos_class_user_interactive: c_uint = 0x21;

/// The running app's window hosts, for the platform's loop-turn callback; null once every
/// host stopped, which ends the event loop.
var active_pool: std.atomic.Value(?*Pool) = .init(null);

/// Offsets each opened window from the main window's top-left corner, in points.
const cascade_offset: f64 = 32;

pub fn run(comptime App: type, app: *App, backing: std.mem.Allocator, io: std.Io) !void {
    app.beginInit(backing);
    const gpa = app.guard.allocator();

    const platform = try gpa.create(MacPlatform);
    defer gpa.destroy(platform);
    try platform.initInPlace();
    defer platform.deinit();

    var windows: [App.window_count]*PlatformWindow = undefined;
    try createWindows(App, gpa, platform, &windows);
    defer for (windows) |window| window.deinit();
    try platform.installMainMenu(gpa, &.{
        .budget = &App.limits.menu,
        .entries = App.menu_table.entries,
        .app = platform.app,
        .quit_window = windows[0].ns_window,
    });
    defer platform.deinitMainMenu(gpa);

    try app.initCore(io, @floatCast(windows[0].scale_factor));
    defer app.deinit();

    var cores: [App.window_count]*core_window.Window = undefined;
    for (&cores, 0..) |*core, index| core.* = app.coreWindow(@intCast(index));
    const pool = try gpa.create(Pool);
    defer gpa.destroy(pool);
    try pool.initInPlace(gpa, &.{
        .platform = platform,
        .windows = &windows,
        .cores = &cores,
        .app = app,
        .tick_main = App.tickWindowMainErased,
        .menu_checked = App.menuCheckedErased,
        .kind_of = App.windowKindOf,
        .kinds = &App.window_kinds,
        .io = io,
    });
    defer pool.deinit(gpa);

    app.finishInit();
    defer app.stop();
    assert(app.guard.lifecycle == .running);
    pool.hosts[0].scheduleTick();
    platform.run();
}

/// Creates every window the budget allows during initialization: the main window shown,
/// the rest ordered out until `effects.openWindow` claims them (contract decision 31).
fn createWindows(
    comptime App: type,
    gpa: std.mem.Allocator,
    platform: *MacPlatform,
    windows: *[App.window_count]*PlatformWindow,
) !void {
    comptime assert(App.window_count >= 1);
    for (windows, 0..) |*slot, index| {
        errdefer for (windows[0..index]) |done| done.deinit();
        const main = index == 0;
        slot.* = try PlatformWindow.init(gpa, platform, &.{
            .title = App.title,
            .width = @floatFromInt(App.width),
            .height = @floatFromInt(App.height),
            .background_color = App.theme.bg,
            .min_size = if (main) interface.minSize(App.min_width, App.min_height) else null,
            .title_bar = App.title_bar,
            .limits = App.limits_reserved,
            .shaders = App.shaders,
            .visible = main,
        });
    }
    assert(windows[0].ns_window.msgSend(bool, "isVisible", .{}));
}

/// One host per budgeted window, created at init. Slot 0 is the main window; closing it
/// stops every host and quits. The others open and close within the reserved slots.
pub const Pool = struct {
    platform: *MacPlatform,
    hosts: []Host,
    app: *anyopaque,
    tick_main: *const fn (app: *anyopaque, window: *core_window.Window, now_ns: u64) void,
    menu_checked: *const fn (app: *const anyopaque, index: u16) bool,
    kind_of: *const fn (type_id: usize) u8,
    kinds: []const app_mod.WindowKind,
    open_count: u32,

    pub const Options = struct {
        platform: *MacPlatform,
        windows: []const *PlatformWindow,
        cores: []const *core_window.Window,
        app: *anyopaque,
        tick_main: *const fn (app: *anyopaque, window: *core_window.Window, now_ns: u64) void,
        menu_checked: *const fn (app: *const anyopaque, index: u16) bool,
        kind_of: *const fn (type_id: usize) u8,
        kinds: []const app_mod.WindowKind,
        io: std.Io,
    };

    pub fn initInPlace(self: *Pool, gpa: std.mem.Allocator, options: *const Options) !void {
        assert(options.windows.len == options.cores.len);
        assert(options.windows.len >= 1);
        assert(options.windows.len <= limits_mod.window_count_ceiling);
        assert(active_pool.load(.acquire) == null);
        self.platform = options.platform;
        self.app = options.app;
        self.tick_main = options.tick_main;
        self.menu_checked = options.menu_checked;
        self.kind_of = options.kind_of;
        self.kinds = options.kinds;
        self.open_count = 1;
        self.hosts = try gpa.alloc(Host, options.windows.len);
        errdefer gpa.free(self.hosts);
        for (self.hosts, 0..) |*host, index| {
            errdefer for (self.hosts[0..index]) |*done| done.deinit();
            try host.initInPlace(.{
                .pool = self,
                .index = @intCast(index),
                .window = options.windows[index],
                .core = options.cores[index],
                .io = options.io,
            });
        }
        self.platform.setLoopTurnCallback(onLoopTurn);
        if (self.platform.menu_bar) |menu_bar| menu_bar.bind(.{
            .context = self,
            .perform = menuPerform,
            .claims = menuClaims,
            .checked = menuChecked,
        });
        active_pool.store(self, .release);
        assert(self.hosts[0].open.load(.monotonic));
    }

    pub fn deinit(self: *Pool, gpa: std.mem.Allocator) void {
        self.stopAll();
        if (self.platform.menu_bar) |menu_bar| menu_bar.bind(null);
        self.platform.setLoopTurnCallback(null);
        for (0..self.hosts.len) |offset| self.hosts[self.hosts.len - 1 - offset].deinit();
        gpa.free(self.hosts);
        assert(active_pool.load(.acquire) == null);
    }

    /// Stops every window's render thread and ends the loop; the main window's close.
    pub fn stopAll(self: *Pool) void {
        for (self.hosts) |*host| host.stop();
        active_pool.store(null, .release);
        assert(self.hosts[0].thread == null);
    }

    /// Claims a free slot for a window of `kind` and shows it. No free slot is a capacity
    /// planning error: `ResourceLimits.window.count_max` is too low for the app.
    fn open(self: *Pool, opener: *const Host, kind: u8) void {
        assert(kind >= 1);
        assert(kind <= self.kinds.len);
        assert(self.open_count <= self.hosts.len);
        const host = self.freeHost() orelse std.debug.panic("window pool 'windows' " ++
            "exhausted: capacity {d} (ResourceLimits.window.count_max), {d} open, 1 " ++
            "requested (a {s} window, frame {d} of the opener). Raise count_max.", .{
            self.hosts.len,
            self.open_count,
            self.kinds[kind - 1].title,
            opener.core.frame_number,
        });
        assert(!host.close_pending);
        assert(!host.core.frame_in_flight.load(.acquire));
        core_window.reopen(host.core, kind);
        const info = &self.kinds[kind - 1];
        host.open.store(true, .release);
        self.open_count += 1;
        host.window.show(&.{
            .title = info.title,
            .width = @floatFromInt(info.width),
            .height = @floatFromInt(info.height),
            .top_left = self.cascadePoint(host.index),
        });
        host.scheduleTick();
        assert(self.open_count <= self.hosts.len);
    }

    /// Windows share `State`: when handlers ran in `changed`'s tick, every other open window
    /// rebuilds. A rebuild runs no handlers, so this never echoes back.
    fn renderOthers(self: *Pool, changed: *const Host) void {
        for (self.hosts) |*host| {
            if (host == changed) continue;
            if (!host.open.load(.acquire)) continue;
            assert(host.core.phase == .idle);
            host.core.render_requested = true;
            host.scheduleTick();
        }
    }

    fn freeHost(self: *Pool) ?*Host {
        for (self.hosts[1..]) |*host| {
            if (!host.open.load(.acquire)) return host;
        }
        return null;
    }

    fn cascadePoint(self: *const Pool, index: u8) appkit.NSPoint {
        assert(index > 0);
        const main = self.hosts[0].window.ns_window;
        const frame: appkit.NSRect = main.msgSend(appkit.NSRect, "frame", .{});
        const offset = cascade_offset * @as(f64, @floatFromInt(index));
        return .{ .x = frame.origin.x + offset, .y = frame.origin.y + frame.size.height - offset };
    }

    /// Hides a closing extra window once its last frame presented; frees its slot.
    fn finishClose(self: *Pool, host: *Host) void {
        assert(host.index > 0);
        assert(host.close_pending);
        assert(!host.core.frame_in_flight.load(.acquire));
        assert(self.open_count > 1);
        host.close_pending = false;
        host.open.store(false, .release);
        self.open_count -= 1;
        host.window.hide();
        host.ime_owner = null;
        host.ime_rect = null;
        assert(!host.open.load(.monotonic));
    }

    /// Hidden windows draw nothing, but stay atlas consumers so the shared upload journal
    /// can retire uploads and a reopened window has every glyph. Each consumes its pending
    /// uploads here, on the main thread, after an open window built a frame.
    fn syncHiddenAtlases(self: *Pool) void {
        for (self.hosts[1..]) |*host| {
            if (host.open.load(.acquire)) continue;
            if (host.core.frame_in_flight.load(.acquire)) continue;
            const uploads = host.core.resources.atlas_uploads;
            const key = host.core.atlas_consumer_key;
            if (!uploads.hasPending(key)) continue;
            core_backend.uploadPendingAtlases(&host.window.renderer, uploads, key);
            host.window.renderer.commitUploads();
        }
    }

    /// The host of the key Gooey window, or the main window's when none is key; menu items
    /// act on it (contract decision 30).
    fn keyHost(self: *Pool) *Host {
        const key = self.platform.app.msgSend(objc.c.id, "keyWindow", .{});
        for (self.hosts) |*host| {
            if (!host.open.load(.acquire)) continue;
            if (host.window.ns_window.value == key) return host;
        }
        return &self.hosts[0];
    }
};

pub const Host = struct {
    pool: *Pool,
    index: u8,
    window: *PlatformWindow,
    core: *core_window.Window,
    /// Shown and ticking; the render thread reads it, so it is atomic.
    open: std.atomic.Value(bool),
    /// `effects.closeWindow` ran; the window hides once its frame in flight presents.
    close_pending: bool,
    io: std.Io,
    start: std.Io.Timestamp,
    query: core_router.Query,
    link: objc.Object,
    thread: ?std.Thread,
    render_loop: std.atomic.Value(?CFRunLoopRef),
    tick_scheduled: std.atomic.Value(bool),
    render_deadline_ns: std.atomic.Value(u64),
    stopping: std.atomic.Value(bool),
    viewport_clamp_logged: bool,
    cursor: core_element.CursorShape,
    theme: ?*const core_element.Theme,
    ime_rect: ?records.Rect,
    ime_owner: ?core_window.ElementId,
    built_frame_number: u64,
    built_marked_length_utf16: c_ulong,
    presented: if (frame_trace.enabled) PresentedRing else void,

    pub const Options = struct {
        pool: *Pool,
        index: u8,
        window: *PlatformWindow,
        core: *core_window.Window,
        io: std.Io,
    };

    pub fn initInPlace(self: *Host, options: Options) !void {
        assert(options.core.presenter == null);
        assert(options.index < options.pool.hosts.len);
        self.pool = options.pool;
        self.index = options.index;
        self.window = options.window;
        self.core = options.core;
        self.open = .init(options.index == 0);
        self.close_pending = false;
        self.io = options.io;
        self.start = std.Io.Timestamp.now(options.io, .awake);
        self.query = .{ .window = options.core };
        self.thread = null;
        self.render_loop = .init(null);
        self.tick_scheduled = .init(false);
        self.render_deadline_ns = .init(core_window.deadline_none);
        self.stopping = .init(false);
        self.viewport_clamp_logged = false;
        self.cursor = .default;
        self.theme = null;
        applyAppearance(self);
        self.ime_rect = null;
        self.ime_owner = null;
        self.built_frame_number = 0;
        self.built_marked_length_utf16 = 0;
        if (frame_trace.enabled) self.presented = .{};
        self.bindWindow();
        errdefer self.unbindWindow();
        self.link = try createLink(self);
        errdefer self.link.release();
        self.thread = try std.Thread.spawn(.{}, renderThreadMain, .{self});
        while (self.render_loop.load(.acquire) == null) std.atomic.spinLoopHint();
        assert(self.thread != null);
    }

    fn bindWindow(self: *Host) void {
        const resources = self.core.resources;
        const key = @intFromPtr(self.window);
        resources.registerAtlasConsumer(key);
        self.core.atlas_consumer_key = key;
        self.window.bindCore(.{
            .queue = &self.core.queue,
            .query = &self.query,
            .context = self,
            .schedule_tick = scheduleTickErased,
        });
        self.window.setCloseCallback(onClose);
        self.core.window_service = .{
            .context = self,
            .open = serviceOpen,
            .close = serviceClose,
        };
        self.core.presenter = .{ .context = self, .draw = draw };
        self.core.file_dialog = .{ .context = self, .open = openDialog };
        self.core.bindWake(.{ .context = self, .wake = scheduleTickErased });
        self.core.clipboard.service = .{
            .context = self,
            .read = clipboardRead,
            .write = clipboardWrite,
        };
        self.core.bindScreenReader(self.window.ns_window, self.window.ns_view);
        self.core.bindViewport(.{
            .width = @floatCast(self.window.size.width),
            .height = @floatCast(self.window.size.height),
            .scale_factor = @floatCast(self.window.scale_factor),
        });
        assert(self.window.core != null);
    }

    pub fn deinit(self: *Host) void {
        assert(self.core.presenter.?.context == @as(*anyopaque, self));
        self.stop();
        self.unbindWindow();
    }

    fn unbindWindow(self: *Host) void {
        assert(self.thread == null);
        assert(self.core.atlas_consumer_key == @intFromPtr(self.window));
        self.core.resources.unregisterAtlasConsumer(self.core.atlas_consumer_key);
        self.core.window_service = null;
        self.core.presenter = null;
        self.core.file_dialog = null;
        self.core.bindWake(null);
        self.core.clipboard.service = null;
        self.core.unbindScreenReader();
    }

    pub fn stop(self: *Host) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        const thread = self.thread orelse return;
        CFRunLoopStop(self.render_loop.load(.acquire).?);
        thread.join();
        self.thread = null;
        if (frame_trace.enabled) self.presented.releaseAll();
        self.link.release();
        assert(self.thread == null);
    }

    pub fn scheduleTick(self: *Host) void {
        if (self.tick_scheduled.swap(true, .acq_rel)) return;
        dispatch_async_f(@ptrCast(&_dispatch_main_q), self, mainTick);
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
};

fn mainTick(context: ?*anyopaque) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(context.?));
    host.tick_scheduled.store(false, .release);
    if (host.stopping.load(.acquire)) return;
    if (!host.open.load(.acquire)) return;
    if (host.core.phase != .idle) return;
    const pool = host.pool;
    if (!host.close_pending) {
        const handler_runs = host.core.handler_run_count;
        pool.tick_main(pool.app, host.core, host.nowNs());
        if (host.core.handler_run_count != handler_runs) pool.renderOthers(host);
        applyCursor(host);
        applyAppearance(host);
        syncIme(host);
        host.render_deadline_ns.store(host.core.render_deadline_ns, .release);
        if (host.core.quit_requested) {
            pool.stopAll();
            pool.platform.quit();
            return;
        }
        pool.syncHiddenAtlases();
    }
    const in_flight = host.core.frame_in_flight.load(.acquire);
    if (host.close_pending) {
        // The display link presents the last frame and schedules the tick that hides it.
        if (!in_flight) pool.finishClose(host);
        return;
    }
    const pending = host.core.render_requested or host.core.queue.count > 0;
    if (pending and !in_flight) host.scheduleTick();
}

fn syncIme(host: *Host) void {
    assert(host.core.phase == .idle);
    if (host.core.rendered().frame_number == host.built_frame_number) {
        host.window.rendered_marked_length_utf16 = host.built_marked_length_utf16;
    }
    if (host.core.frame_number != host.built_frame_number) {
        host.built_frame_number = host.core.frame_number;
        host.built_marked_length_utf16 = host.window.marked_length_utf16;
    }
    endStaleComposition(host);
    const rect = host.query.imeCursorRect();
    if (std.meta.eql(rect, host.ime_rect)) return;
    host.ime_rect = rect;
    const context = host.window.ns_view.msgSend(objc.c.id, "inputContext", .{});
    if (context == null) return;
    objc.Object.fromId(context).msgSend(void, "invalidateCharacterCoordinates", .{});
}

fn endStaleComposition(host: *Host) void {
    const owner = host.query.imeOwner();
    if (std.meta.eql(owner, host.ime_owner)) return;
    host.ime_owner = owner;
    if (!host.window.hasMarkedText()) return;
    host.window.clearMarkedText();
    assert(!host.window.hasMarkedText());
    const context = host.window.ns_view.msgSend(objc.c.id, "inputContext", .{});
    if (context == null) return;
    objc.Object.fromId(context).msgSend(void, "discardMarkedText", .{});
}

fn applyCursor(host: *Host) void {
    assert(host.core.phase == .idle);
    if (host.core.cursor == host.cursor) return;
    host.window.setCursorShape(host.core.cursor);
    host.cursor = host.core.cursor;
    assert(host.cursor == host.core.cursor);
}

fn applyAppearance(host: *Host) void {
    assert(host.core.phase == .idle);
    if (host.theme == host.core.theme) return;
    host.window.setAppearance(host.core.theme.isDark());
    host.theme = host.core.theme;
    assert(host.theme.? == host.core.theme);
}

/// The main window's close button stops every window and quits; an extra window's closes
/// that window, as `effects.closeWindow` in it does, and AppKit keeps it for a later open.
fn onClose(window: *PlatformWindow) bool {
    const binding = window.core orelse return true;
    const host: *Host = @ptrCast(@alignCast(binding.context));
    assert(host.window == window);
    if (host.index == 0) {
        host.pool.stopAll();
        host.pool.platform.postWakeEvent();
        return true;
    }
    if (host.open.load(.acquire)) serviceClose(host);
    return false;
}

fn onLoopTurn(platform: *MacPlatform) void {
    if (active_pool.load(.acquire) != null) return;
    if (platform.isRunning()) platform.quit();
}

fn serviceOpen(context: *anyopaque, type_id: usize) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(host.core.phase == .drain);
    host.pool.open(host, host.pool.kind_of(type_id));
}

fn serviceClose(context: *anyopaque) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(host.index > 0);
    assert(host.open.load(.acquire));
    host.close_pending = true;
    host.scheduleTick();
}

fn createLink(host: *Host) !objc.Object {
    const window = host.window;
    assert(window.ns_view.value != null);
    const NSObject = objc.getClass("NSObject") orelse return error.ClassNotFound;
    const target_class = objc.getClass("GooeyCoreTickTarget") orelse blk: {
        const class = objc.allocateClassPair(NSObject, "GooeyCoreTickTarget") orelse
            return error.ClassNotFound;
        if (!class.addIvar("_gooeyHost")) return error.IvarAddFailed;
        if (!class.addMethod("tick:", displayLinkTick)) return error.MethodAddFailed;
        objc.registerClassPair(class);
        break :blk class;
    };
    const target = target_class.msgSend(objc.Object, "new", .{});
    const host_id: objc.c.id = @ptrCast(host);
    target.setInstanceVariable("_gooeyHost", objc.Object.fromId(host_id));
    const link = window.ns_view.msgSend(objc.Object, "displayLinkWithTarget:selector:", .{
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

fn renderThreadMain(host: *Host) void {
    _ = pthread_set_qos_class_self_np(qos_class_user_interactive, 0);
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const NSRunLoop = objc.getClass("NSRunLoop").?;
    const loop = NSRunLoop.msgSend(objc.Object, "currentRunLoop", .{});
    host.link.msgSend(void, "addToRunLoop:forMode:", .{ loop.value, NSRunLoopCommonModes });
    host.render_loop.store(CFRunLoopGetCurrent(), .release);
    CFRunLoopRun();
    host.link.msgSend(void, "invalidate", .{});
    assert(host.stopping.load(.acquire));
}

fn displayLinkTick(target: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void {
    const pointer = objc.Object.fromId(target).getInstanceVariable("_gooeyHost");
    const host: *Host = @ptrCast(@alignCast(pointer.value orelse return));
    if (host.stopping.load(.acquire)) return;
    // A hidden window has no frame in flight (finishClose waits for it) and draws nothing.
    if (!host.open.load(.acquire)) return;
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

fn draw(
    context: *anyopaque,
    packed_frame: *const core_window.PackedFrame,
    frame: *const records.Frame,
    clear: records.Color,
) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(frame.scale_factor > 0);
    assert(host.core.atlas_consumer_key == @intFromPtr(host.window));
    const renderer = &host.window.renderer;
    const viewport = window_mod.framebufferViewport(.{
        .width = frame.viewport_width,
        .height = frame.viewport_height,
        .scale_factor = frame.scale_factor,
    }, &renderer.limits.window);
    if (viewport.scale_factor < frame.scale_factor and !host.viewport_clamp_logged) {
        host.viewport_clamp_logged = true;
        std.log.warn("core frame {d}: the window exceeds ResourceLimits.window's " ++
            "framebuffer despite its content size cap (full screen?); drawing at scale " ++
            "{d:.2} instead of {d:.2}.", .{
            frame.frame_number,
            viewport.scale_factor,
            frame.scale_factor,
        });
    }
    const size_px = viewport.size_px;
    if (size_px.width != renderer.size_px.width or size_px.height != renderer.size_px.height) {
        renderer.resize(size_px);
    }
    core_backend.checkCapabilities(renderer.capabilities(), packed_frame);
    const uploads = host.core.resources.atlas_uploads;
    core_backend.uploadPendingAtlases(renderer, uploads, host.core.atlas_consumer_key);
    renderer.draw(packed_frame, viewport, clear);
    if (frame_trace.enabled) {
        host.presented.push(&host.core.trace, frame.frame_number, renderer.last_drawable);
    }
}

fn openDialog(
    context: *anyopaque,
    scratch: std.mem.Allocator,
    request_id: u32,
    request: core_handler.FileDialogRequest,
) ?Outcome {
    const host: *Host = @ptrCast(@alignCast(context));
    _ = request_id;
    assert(host.core.phase == .drain);
    defer host.window.ns_window.msgSend(void, "makeKeyAndOrderFront:", .{
        @as(?*anyopaque, null),
    });
    const paths = switch (request.kind) {
        .open => |options| paths: {
            const prompt = file_dialog.promptForPaths(scratch, options);
            const result = (prompt catch |err| return .{ .failed = err }) orelse return .cancelled;
            assert(result.paths.len > 0);
            if (!options.multiple) assert(result.paths.len == 1);
            break :paths core_events.Paths.join(scratch, result.paths);
        },
        .save => |options| paths: {
            const prompt = file_dialog.promptForNewPath(scratch, options);
            const path = (prompt catch |err| return .{ .failed = err }) orelse return .cancelled;
            break :paths core_events.Paths.join(scratch, &.{path});
        },
    };
    const joined = paths catch return .{ .failed = file_dialog.scratchFull() };
    return .{ .file_selected = joined };
}

/// A chosen menu item: its action waits in the key window's queue for the next drain, as
/// a keystroke does, and runs from the router with the shortcut's handler.
fn menuPerform(context: *anyopaque, command: core_events.ActionCommand) void {
    const pool: *Pool = @ptrCast(@alignCast(context));
    assert(command.action != 0);
    const host = pool.keyHost();
    if (host.stopping.load(.acquire)) return;
    host.core.queue.push(.{ .action = command });
    host.scheduleTick();
}

fn menuClaims(context: *anyopaque, action: u64) bool {
    const pool: *Pool = @ptrCast(@alignCast(context));
    const host = pool.keyHost();
    assert(host.core.phase == .idle);
    if (host.stopping.load(.acquire)) return false;
    return host.query.actionClaims(action);
}

fn menuChecked(context: *anyopaque, index: u16) bool {
    const pool: *Pool = @ptrCast(@alignCast(context));
    return pool.menu_checked(pool.app, index);
}

fn clipboardRead(_: *anyopaque, out: []u8) u32 {
    return clipboard.readText(out);
}

fn clipboardWrite(_: *anyopaque, text: []const u8) void {
    if (!clipboard.setText(text)) std.log.warn("core host: clipboard write failed", .{});
}
