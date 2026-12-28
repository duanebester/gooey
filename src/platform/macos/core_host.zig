const std = @import("std");
const objc = @import("objc");
const platform_mod = @import("platform.zig");
const window_mod = @import("window.zig");
const interface = @import("../interface.zig");
const file_dialog = @import("file_dialog.zig");
const clipboard = @import("clipboard.zig");
const open_url = @import("open_url.zig");
const appkit = @import("appkit.zig");
const appearance_mod = @import("appearance.zig");
const metal_host = @import("metal_host.zig");
const core_window = @import("../../core/window.zig");
const core_backend = @import("../../core/backend.zig");
const core_element = @import("../../core/element.zig");
const Appearance = @import("../../core/theme.zig").Appearance;
const core_tick = @import("../../core/tick.zig");
const core_router = @import("../../core/router.zig");
const core_events = @import("../../core/events.zig");
const core_handler = @import("../../core/handler.zig");
const records = @import("../../core/records.zig");
const limits_mod = @import("../../core/limits.zig");
const app_mod = @import("../../core/app.zig");

const assert = std.debug.assert;

const MacPlatform = platform_mod.MacPlatform;
const PlatformWindow = window_mod.Window;
const Outcome = core_events.Completion.Outcome;

extern "c" var NSWorkspaceScreensDidWakeNotification: objc.c.id;
extern "c" var NSWindowDidDeminiaturizeNotification: objc.c.id;
extern "c" var NSWindowDidChangeOcclusionStateNotification: objc.c.id;

const ns_window_occlusion_visible: c_ulong = 1 << 1;
const wake_host_ivar = "_gooeyWakeHost";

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
/// the rest ordered out until `effects.openWindow` claims them.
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
    appearance: Appearance,
    appearance_observer: appearance_mod.Observer,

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
        errdefer for (self.hosts) |*host| host.deinit();
        self.appearance = appearance_mod.read(self.platform.app);
        self.hosts[0].pushAppearance();
        try self.appearance_observer.start(.{
            .app = self.platform.app,
            .context = self,
            .changed = appearanceChanged,
        });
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
        self.appearance_observer.stop();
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
        assert(!self.hosts[0].render.running());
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
        // The setting may have changed while this window was closed.
        host.pushAppearance();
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

    fn appearanceChanged(context: *anyopaque, appearance: Appearance) void {
        const self: *Pool = @ptrCast(@alignCast(context));
        assert(self.open_count >= 1);
        if (active_pool.load(.acquire) != self) return;
        if (self.appearance == appearance) return;
        self.appearance = appearance;
        for (self.hosts) |*host| {
            if (!host.open.load(.acquire)) continue;
            host.pushAppearance();
            host.scheduleTick();
        }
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
        host.open.store(false, .seq_cst);
        waitPresentEnded(host);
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
    /// act on it.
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
    presenting: std.atomic.Value(bool),
    /// `effects.closeWindow` ran; the window hides once its frame in flight presents.
    close_pending: bool,
    io: std.Io,
    start: std.Io.Timestamp,
    query: core_router.Query,
    render: metal_host.RenderLoop,
    frame_presenter: metal_host.FramePresenter,
    tick_scheduled: std.atomic.Value(bool),
    stopping: std.atomic.Value(bool),
    cursor: core_element.CursorShape,
    theme: ?*const core_element.Theme,
    ime_rect: ?records.Rect,
    ime_owner: ?core_window.ElementId,
    built_frame_number: u64,
    built_marked_length_utf16: c_ulong,
    wake_observer: ?objc.Object,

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
        self.presenting = .init(false);
        self.close_pending = false;
        self.io = options.io;
        self.start = std.Io.Timestamp.now(options.io, .awake);
        self.query = .{ .window = options.core };
        self.frame_presenter = .init(&options.window.renderer, options.core);
        self.tick_scheduled = .init(false);
        self.stopping = .init(false);
        self.cursor = .default;
        self.theme = null;
        applyAppearance(self);
        self.ime_rect = null;
        self.ime_owner = null;
        self.built_frame_number = 0;
        self.built_marked_length_utf16 = 0;
        self.wake_observer = null;
        self.bindWindow();
        errdefer self.unbindWindow();
        try self.frame_presenter.initVideo();
        errdefer self.frame_presenter.deinit();
        assert(self.window.ns_view.value != null);
        try self.render.start(
            self.window.ns_view,
            "GooeyCoreTickTarget",
            .{
                .wake = .{ .context = self, .wake = scheduleTickErased },
                .now_ns = nowNsErased,
                .on_poll = pollVideoErased,
            },
            displayLinkTick,
            fallbackTick,
        );
        errdefer self.render.stop();
        try self.registerWakeObserver();
        if (!self.open.load(.acquire)) self.render.park();
        assert(self.render.running());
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
        self.core.redraws_pulses = true;
        self.core.file_dialog = .{ .context = self, .open = openDialog };
        self.core.bindWake(.{ .context = self, .wake = scheduleTickErased });
        self.core.clipboard.service = .{
            .context = self,
            .read = clipboardRead,
            .write = clipboardWrite,
        };
        self.core.url_opener.service = .{ .context = self, .open = openUrl };
        self.core.bindScreenReader(self.window.ns_window, self.window.ns_view);
        self.core.bindViewport(.{
            .width = @floatCast(self.window.size.width),
            .height = @floatCast(self.window.size.height),
            .scale_factor = @floatCast(self.window.scale_factor),
        });
        assert(self.window.core != null);
    }

    fn pushAppearance(self: *Host) void {
        assert(self.window.core != null);
        self.core.queue.push(.{ .window = .{ .appearance = self.pool.appearance } });
    }

    pub fn deinit(self: *Host) void {
        assert(self.core.presenter.?.context == @as(*anyopaque, self));
        self.stop();
        self.unbindWindow();
    }

    fn unbindWindow(self: *Host) void {
        assert(!self.render.running());
        assert(self.core.atlas_consumer_key == @intFromPtr(self.window));
        self.core.resources.unregisterAtlasConsumer(self.core.atlas_consumer_key);
        self.core.window_service = null;
        self.core.presenter = null;
        self.core.file_dialog = null;
        self.core.bindWake(null);
        self.core.clipboard.service = null;
        self.core.url_opener.service = null;
        self.core.unbindScreenReader();
    }

    pub fn stop(self: *Host) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        self.unregisterWakeObserver();
        if (!self.render.running()) return;
        self.render.stop();
        self.frame_presenter.deinit();
        assert(!self.render.running());
    }

    fn registerWakeObserver(self: *Host) !void {
        assert(self.wake_observer == null);
        assert(self.window.ns_window.value != null);
        const class = try wakeObserverClass();
        const observer = class.msgSend(objc.Object, "new", .{});
        observer.setInstanceVariable(
            wake_host_ivar,
            objc.Object.fromId(@as(objc.c.id, @ptrCast(self))),
        );
        const workspace = objc.getClass("NSWorkspace").?.msgSend(
            objc.Object,
            "sharedWorkspace",
            .{},
        );
        const ws_center = workspace.msgSend(objc.Object, "notificationCenter", .{});
        ws_center.msgSend(void, "addObserver:selector:name:object:", .{
            observer.value,
            objc.sel("screensDidWake:").value,
            NSWorkspaceScreensDidWakeNotification,
            @as(?*anyopaque, null),
        });
        const center = objc.getClass("NSNotificationCenter").?.msgSend(
            objc.Object,
            "defaultCenter",
            .{},
        );
        center.msgSend(void, "addObserver:selector:name:object:", .{
            observer.value,
            objc.sel("windowDidReturn:").value,
            NSWindowDidDeminiaturizeNotification,
            self.window.ns_window.value,
        });
        center.msgSend(void, "addObserver:selector:name:object:", .{
            observer.value,
            objc.sel("occlusionDidChange:").value,
            NSWindowDidChangeOcclusionStateNotification,
            self.window.ns_window.value,
        });
        self.wake_observer = observer;
        assert(self.wake_observer != null);
    }

    fn unregisterWakeObserver(self: *Host) void {
        const observer = self.wake_observer orelse return;
        self.wake_observer = null;
        const workspace = objc.getClass("NSWorkspace").?.msgSend(
            objc.Object,
            "sharedWorkspace",
            .{},
        );
        const ws_center = workspace.msgSend(objc.Object, "notificationCenter", .{});
        ws_center.msgSend(void, "removeObserver:", .{observer.value});
        const center = objc.getClass("NSNotificationCenter").?.msgSend(
            objc.Object,
            "defaultCenter",
            .{},
        );
        center.msgSend(void, "removeObserver:", .{observer.value});
        observer.release();
        assert(self.wake_observer == null);
    }

    pub fn scheduleTick(self: *Host) void {
        if (self.tick_scheduled.swap(true, .acq_rel)) return;
        metal_host.dispatchMain(self, mainTick);
    }

    fn scheduleTickErased(context: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(context));
        self.scheduleTick();
    }

    fn nowNsErased(context: *anyopaque) u64 {
        const self: *const Host = @ptrCast(@alignCast(context));
        return self.nowNs();
    }

    fn pollVideoErased(context: *anyopaque, link_stalled: bool) void {
        const self: *Host = @ptrCast(@alignCast(context));
        if (self.stopping.load(.acquire)) return;
        if (!self.open.load(.acquire)) return;
        self.frame_presenter.video.pollPlayback(link_stalled);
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
        if (host.core.quit_requested) {
            pool.stopAll();
            pool.platform.quit();
            return;
        }
        pool.syncHiddenAtlases();
        host.frame_presenter.video.syncSleepIfDirty();
    }
    const in_flight = host.core.frame_in_flight.load(.acquire);
    host.render.updatePacing(in_flight, .{
        .deadline_ns = if (host.close_pending) null else host.core.renderDeadlineNs(),
        .now_ns = host.nowNs(),
        .textures_demanded = !host.close_pending and host.core.texture_slots.demanded(),
        .pulse_change_ns = if (host.close_pending or in_flight)
            null
        else
            host.frame_presenter.pulseChangeNs(),
    });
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

fn displayLinkTick(target: objc.c.id, _: objc.c.SEL, link: objc.c.id) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(metal_host.hostFromTarget(target) orelse return));
    if (host.stopping.load(.acquire)) return;
    host.presenting.store(true, .seq_cst);
    defer host.presenting.store(false, .seq_cst);
    // A hidden window has no frame in flight (finishClose waits for it) and draws nothing.
    if (!host.open.load(.seq_cst)) return;
    host.render.noteLinkTick();
    const result = host.frame_presenter.tick(link, host.nowNs());
    if (result.wake_main) host.scheduleTick();
}

fn fallbackTick(context: ?*anyopaque) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(context orelse return));
    if (host.stopping.load(.acquire)) return;
    host.presenting.store(true, .seq_cst);
    defer host.presenting.store(false, .seq_cst);
    if (!host.open.load(.seq_cst)) return;
    const result = host.frame_presenter.tickFallback(host.nowNs());
    if (result.wake_main) host.scheduleTick();
}

const present_wait_spin_count_max: u32 = 1 << 30;

fn waitPresentEnded(host: *Host) void {
    assert(!host.open.load(.seq_cst));
    var spin_count: u32 = 0;
    while (host.presenting.load(.seq_cst)) : (spin_count += 1) {
        if (spin_count == present_wait_spin_count_max) {
            std.debug.panic("window {d}: a render callback did not finish within {d} " ++
                "spins of closing.", .{ host.index, present_wait_spin_count_max });
        }
        std.atomic.spinLoopHint();
    }
    assert(!host.presenting.load(.seq_cst));
}

fn wakeObserverClass() !objc.Class {
    if (objc.getClass("GooeyWakeObserver")) |class| return class;
    const NSObject = objc.getClass("NSObject") orelse return error.ClassNotFound;
    const class = objc.allocateClassPair(NSObject, "GooeyWakeObserver") orelse
        return error.ClassAllocationFailed;
    if (!class.addIvar(wake_host_ivar)) return error.IvarAddFailed;
    if (!class.addMethod("screensDidWake:", screensDidWake)) return error.MethodAddFailed;
    if (!class.addMethod("windowDidReturn:", windowDidReturn)) return error.MethodAddFailed;
    if (!class.addMethod("occlusionDidChange:", occlusionDidChange)) return error.MethodAddFailed;
    objc.registerClassPair(class);
    return class;
}

fn hostFromWakeObserver(observer: objc.c.id) ?*Host {
    assert(observer != null);
    const pointer = objc.Object.fromId(observer).getInstanceVariable(wake_host_ivar);
    const raw = pointer.value orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn recoverHostOnWake(host: *Host) void {
    if (host.stopping.load(.acquire)) return;
    if (!host.open.load(.acquire)) return;
    host.render.kickAfterWake();
    host.frame_presenter.video.recoverAfterWake();
    host.scheduleTick();
}

fn screensDidWake(observer: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void {
    const host = hostFromWakeObserver(observer) orelse return;
    recoverHostOnWake(host);
}

fn windowDidReturn(observer: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void {
    const host = hostFromWakeObserver(observer) orelse return;
    recoverHostOnWake(host);
}

fn occlusionDidChange(observer: objc.c.id, _: objc.c.SEL, _: objc.c.id) callconv(.c) void {
    const host = hostFromWakeObserver(observer) orelse return;
    const state = host.window.ns_window.msgSend(c_ulong, "occlusionState", .{});
    if ((state & ns_window_occlusion_visible) == 0) return;
    recoverHostOnWake(host);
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

fn openUrl(_: *anyopaque, url: [:0]const u8) void {
    if (!open_url.open(url)) std.log.warn("core host: could not open {s}", .{url});
}
