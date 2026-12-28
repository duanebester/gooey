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
//! which waits unpresented. Returning to the foreground opens the gate, schedules a tick,
//! and requests a fresh frame. Nothing is created or freed across the transition.
//!
//! Input. Touches reach core as `touch_*` events in points with ids from `TouchTable`;
//! layout passes (rotation, size, scale, safe area) reach it as window events. iOS has one
//! window: no window service is bound, so `effects.openWindow` fails fast in the core.
//!
//! Keyboard. The view stays first responder, so hardware keys always reach it as presses:
//! each becomes `key_down` or `key_up`, and a key-down the keymap claims stops there, as
//! on macOS. Other presses continue to UIKit's text system, which types them through
//! `UIKeyInput.insertText:` as `text_input`, the same path as the software keyboard. After
//! every tick the host shows the software keyboard while a text field owns the IME and
//! hides it otherwise; the keyboard's overlap joins the safe area's bottom edge.

const std = @import("std");
const objc = @import("objc");
const platform_mod = @import("platform.zig");
const window_mod = @import("window.zig");
const touch_mod = @import("touch.zig");
const keyboard = @import("keyboard.zig");
const clipboard = @import("clipboard.zig");
const open_url = @import("open_url.zig");
const uikit = @import("uikit.zig");
const play = @import("play.zig");
const text_input = @import("text_input.zig");
const text_objects = @import("text_objects.zig");
const memory_budget = @import("memory_budget.zig");
const metal_host = @import("../macos/metal_host.zig");
const core_window = @import("../../core/window.zig");
const core_tick = @import("../../core/tick.zig");
const core_router = @import("../../core/router.zig");
const images = @import("../../core/images.zig");
const reservation = @import("../../core/reservation.zig");
const element = @import("../../core/element.zig");
const Appearance = @import("../../core/theme.zig").Appearance;
const records = @import("../../core/records.zig");
const input = @import("../../input/events.zig");
const Keystroke = @import("../../input/keystroke.zig").Keystroke;

const assert = std.debug.assert;

const IosPlatform = platform_mod.IosPlatform;
const PlatformWindow = window_mod.Window;

/// UIKit reports at most a handful of touches or presses per call; this bounds one
/// enumeration of either set.
const set_enumeration_count_max: u32 = 64;
const set_batch_count: u32 = 16;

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
            // Sample before allocating the scene's pools, so their resident pages are
            // not subtracted from headroom and then charged again as reservations.
            const available_bytes = memory_budget.os_proc_available_memory();
            reservation.beginMeasurement();
            // An initialization failure leaves no app to run; report it and stop.
            const host = self.initialize(scene) catch |err| std.debug.panic(
                "gooey iOS host: initialization failed: {t}",
                .{err},
            );
            self.app.finishInit();
            assert(self.app.guard.lifecycle == .running);
            const budget: memory_budget.Budget = .{
                .reserved_bytes = self.app.guard.reserved_bytes +
                    reservation.endMeasurement() + fixed_reserved_bytes,
                .available_bytes = available_bytes,
            };
            budget.validate(&App.limits);
            self.host = host;
            host.scheduleTick();
            if (play.enabled) host.player.start();
        }

        // App.main places App outside the lifecycle allocator; UIKit borrows our fixed
        // text objects from static storage. Count the stacks we request for both workers.
        const fixed_reserved_bytes = @sizeOf(App) + @sizeOf(Self) +
            IosPlatform.static_reserved_bytes + text_input.static_reserved_bytes +
            text_objects.static_reserved_bytes + metal_host.RenderLoop.thread_stack_bytes +
            (if (images.supported) images.worker_stack_bytes else 0);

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
            app.window.images.asset_dir = try openAssetDirectory(self.io);

            const host = try gpa.create(Host);
            errdefer gpa.destroy(host);
            try host.initInPlace(gpa, .{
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

/// Resolve and open the bundle once, before input or the first image request.
fn openAssetDirectory(io: std.Io) !std.Io.Dir {
    const NSBundle = objc.getClass("NSBundle") orelse return error.ClassNotFound;
    const bundle = NSBundle.msgSend(objc.Object, "mainBundle", .{});
    const url = bundle.msgSend(objc.Object, "resourceURL", .{});
    if (url.value == null) return error.NoBundleResourceDirectory;
    var bytes: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (!url.msgSend(bool, "getFileSystemRepresentation:maxLength:", .{
        &bytes, @as(c_ulong, bytes.len),
    })) return error.BundleResourcePathTooLong;
    const len = std.mem.indexOfScalar(u8, &bytes, 0) orelse
        return error.BundleResourcePathTooLong;
    assert(len < bytes.len);
    assert(std.fs.path.isAbsolute(bytes[0..len]));
    return std.Io.Dir.openDirAbsolute(io, bytes[0..len], .{});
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
    /// Open while the scene is in the foreground; the render thread presents only then.
    foreground: std.atomic.Value(bool),
    /// The render thread is inside a display-link callback that may present.
    presenting: std.atomic.Value(bool),
    presented_count: std.atomic.Value(u64),
    touches: touch_mod.TouchTable,
    safe_area: element.Edges,
    appearance: Appearance,
    query: core_router.Query,
    text_input_state: text_input.State,
    /// Modifier keys held, as last reported to core.
    modifiers: input.Modifiers,
    /// Hardware keys down, so text UIKit types for a key core already saw is not repeated.
    held_keys: input.HeldKeys,
    /// A text field owns the IME in the rendered frame, so the software keyboard shows.
    keyboard_wanted: bool,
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

    pub fn initInPlace(self: *Host, gpa: std.mem.Allocator, options: Options) !void {
        assert(options.core.presenter == null);
        assert(options.core.clipboard.service == null);
        assert(options.window.size.width >= 1);
        self.window = options.window;
        self.core = options.core;
        self.app = options.app;
        self.tick_main = options.tick_main;
        self.io = options.io;
        self.start = std.Io.Timestamp.now(options.io, .awake);
        self.frame_presenter = .init(&options.window.renderer, options.core);
        self.tick_scheduled = .init(false);
        self.foreground = .init(true);
        self.presenting = .init(false);
        self.presented_count = .init(0);
        self.touches = .init(options.touch_count_max);
        self.safe_area = .zero;
        self.appearance = options.window.readLayout().appearance;
        self.query = .{ .window = options.core };
        self.modifiers = .{};
        self.held_keys = .empty;
        self.keyboard_wanted = false;
        self.quit_ignored_logged = false;
        try self.text_input_state.initInPlace(gpa, options.window.view, options.core, .{
            .context = self,
            .wake = scheduleTickErased,
        });
        errdefer self.text_input_state.deinit(gpa);
        self.core.clipboard.service = try clipboard.init();
        self.core.url_opener.service = .{ .context = self, .open = openUrl };
        if (play.enabled) self.player.initInPlace(playSink(self));
        self.bindCore();
        errdefer self.unbindCore();
        try self.frame_presenter.initVideo();
        errdefer self.frame_presenter.deinit();
        const CADisplayLink = objc.getClass("CADisplayLink") orelse return error.ClassNotFound;
        try self.render.start(
            CADisplayLink,
            "GooeyIOSTickTarget",
            .{
                .wake = .{ .context = self, .wake = scheduleTickErased },
                .now_ns = nowNsErased,
                .on_poll = pollVideoErased,
            },
            displayLinkTick,
            fallbackTick,
        );
        // First responder receives hardware keys from launch; with no text field focused
        // its input view is the empty one, so no keyboard shows.
        if (!self.window.view.msgSend(bool, "becomeFirstResponder", .{})) {
            std.log.warn("iOS host: the view refused first responder; keys will not arrive", .{});
        }
        assert(self.render.running());
    }

    fn bindCore(self: *Host) void {
        assert(self.core.phase == .idle);
        const key = @intFromPtr(self.window);
        self.core.resources.registerAtlasConsumer(key);
        self.core.atlas_consumer_key = key;
        self.core.presenter = .{ .context = self, .draw = draw };
        self.core.redraws_pulses = true;
        self.core.bindWake(.{ .context = self, .wake = scheduleTickErased });
        self.core.bindScreenReader(null, null);
        self.core.bindViewport(.{
            .width = @floatCast(self.window.size.width),
            .height = @floatCast(self.window.size.height),
            .scale_factor = @floatCast(self.window.scale_factor),
        });
        self.core.queue.push(.{ .window = .{ .appearance = self.appearance } });
        IosPlatform.bindView(.{
            .context = self,
            .touches = onTouches,
            .presses = onPresses,
            .insert_text = onInsertText,
            .delete_backward = onDeleteBackward,
            .input_view = onInputView,
            .keyboard_frame = onKeyboardFrame,
            .layout = onLayout,
        });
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
        clipboard.deinit(&self.core.clipboard.service.?);
        self.core.clipboard.service = null;
        self.core.url_opener.service = null;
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
        if (!self.foreground.load(.seq_cst)) return;
        self.frame_presenter.video.pollPlayback(link_stalled);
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
        self.core.media.pauseAll();
        self.render.park();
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
            "requesting a frame", .{
            self.core.frame_number,
            self.presented_count.load(.acquire),
        });
        self.foreground.store(true, .seq_cst);
        assert(self.core.phase == .idle);
        self.render.kickAfterWake();
        self.core.render_requested = true;
        self.scheduleTick();
    }

    /// Delivers a layout pass's changes: a new size or scale as a resize, new insets as a
    /// safe-area event, and a light or dark switch as an appearance event. Rotation arrives
    /// this way.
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
        if (layout.appearance != self.appearance) {
            self.appearance = layout.appearance;
            self.core.queue.push(.{ .window = .{ .appearance = layout.appearance } });
        }
        self.scheduleTick();
        assert(std.meta.eql(self.safe_area, layout.safe_area));
        assert(self.appearance == layout.appearance);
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

    /// A key goes down or up. Returns whether core's keymap claims a key-down; a claimed
    /// key stops at Gooey and an unclaimed one continues to UIKit's text system.
    pub fn pressKey(self: *Host, down: bool, event: input.KeyEvent) bool {
        if (event.key != .unknown) {
            self.held_keys.setValue(@backingInt(event.key), down);
        }
        self.core.queue.push(.{ .input = if (down)
            .{ .key_down = event }
        else
            .{ .key_up = event } });
        self.scheduleTick();
        if (!down) return false;
        assert(self.core.phase == .idle);
        return self.query.keymapClaims(event);
    }

    /// A modifier key changed the held modifiers; core hears of the new set only.
    fn setModifiers(self: *Host, modifiers: input.Modifiers) void {
        assert(modifiers._pad == 0);
        if (std.meta.eql(modifiers, self.modifiers)) return;
        self.modifiers = modifiers;
        self.core.queue.push(.{ .input = .{ .modifiers_changed = modifiers } });
        self.scheduleTick();
    }

    /// Committed text from `UIKeyInput`, typed on the software keyboard or by a hardware
    /// key the keymap left unclaimed. Return and tab arrive as keys instead.
    pub fn insertText(self: *Host, text: []const u8) void {
        assert(text.len > 0);
        if (keyboard.controlKey(text)) |code| {
            self.tapKey(code);
            return;
        }
        self.text_input_state.insert(text);
    }

    /// A key the software keyboard reports as text or `deleteBackward`. When the hardware
    /// key is down, its press already reached core, so the echo is dropped.
    pub fn tapKey(self: *Host, code: input.KeyCode) void {
        assert(code != .unknown);
        if (self.held_keys.isSet(@backingInt(code))) return;
        const event: input.KeyEvent = .{
            .key = code,
            .modifiers = self.modifiers,
            .characters = null,
            .characters_ignoring_modifiers = null,
            .is_repeat = false,
        };
        _ = self.pressKey(true, event);
        _ = self.pressKey(false, event);
        assert(!self.held_keys.isSet(@backingInt(code)));
    }

    /// Shows the software keyboard while a text field owns the IME in the rendered frame,
    /// and hides it otherwise, by swapping the view's input view; it stays first responder.
    fn syncKeyboard(self: *Host) void {
        self.text_input_state.sync();
        const wanted = self.text_input_state.document.owner != .root;
        if (wanted == self.keyboard_wanted) return;
        self.keyboard_wanted = wanted;
        assert(self.window.view.value != null);
        self.window.view.msgSend(void, "reloadInputViews", .{});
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

/// Calls `visitor.visit(item)` for each object of `set`, an NSSet, without allocating.
/// Returns how many objects it visited.
fn forEachInSet(set: objc.Object, visitor: anytype) u32 {
    assert(set.value != null);
    var state = std.mem.zeroes(uikit.NSFastEnumerationState);
    var batch: [set_batch_count]objc.c.id = @splat(null);
    var seen: u32 = 0;
    while (seen < set_enumeration_count_max) {
        const count = set.msgSend(c_ulong, "countByEnumeratingWithState:objects:count:", .{
            &state,
            &batch,
            @as(c_ulong, set_batch_count),
        });
        if (count == 0) return seen;
        assert(count <= set_batch_count);
        for (state.items_ptr.?[0..count]) |item| visitor.visit(item);
        seen += @intCast(count);
    }
    std.debug.panic("iOS host: a UIKit set held more than {d} objects", .{
        set_enumeration_count_max,
    });
}

fn onTouches(context: *anyopaque, phase: platform_mod.TouchPhase, touches: objc.Object) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(touches.value != null);
    if (phase == .cancelled) {
        host.cancelTouches();
        return;
    }
    var visitor: TouchVisitor = .{ .host = host, .phase = phase };
    _ = forEachInSet(touches, &visitor);
}

const TouchVisitor = struct {
    host: *Host,
    phase: platform_mod.TouchPhase,

    fn visit(self: *const TouchVisitor, item: objc.c.id) void {
        forwardTouch(self.host, self.phase, item);
    }
};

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

/// Gooey consumes a press set only when every press in it is a key the keymap claimed;
/// anything else goes on to UIKit, whose text system types it through `insertText:`.
fn onPresses(context: *anyopaque, phase: platform_mod.PressPhase, presses: objc.Object) bool {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(presses.value != null);
    var visitor: PressVisitor = .{ .host = host, .phase = phase, .consumed = true };
    const count = forEachInSet(presses, &visitor);
    return count > 0 and visitor.consumed;
}

const PressVisitor = struct {
    host: *Host,
    phase: platform_mod.PressPhase,
    consumed: bool,

    fn visit(self: *PressVisitor, item: objc.c.id) void {
        if (!forwardPress(self.host, self.phase, item)) self.consumed = false;
    }
};

/// Delivers one `UIPress`. Returns whether core's keymap claimed it.
fn forwardPress(host: *Host, phase: platform_mod.PressPhase, item: objc.c.id) bool {
    assert(item != null);
    // Presses without a key come from remotes and game controllers.
    const ui_key = objc.Object.fromId(item).msgSend(objc.Object, "key", .{});
    if (ui_key.value == null) return false;
    const usage = std.math.cast(u16, ui_key.msgSend(c_long, "keyCode", .{})) orelse
        std.math.maxInt(u16);
    const flags: u64 = @bitCast(@as(i64, ui_key.msgSend(c_long, "modifierFlags", .{})));
    const down = phase == .began;
    if (keyboard.usageKind(usage) == .modifier) {
        host.setModifiers(keyboard.applyModifierKey(keyboard.modifiers(flags), usage, down));
        return false;
    }
    return host.pressKey(down, .{
        .key = keyboard.keyCode(usage),
        .modifiers = keyboard.modifiers(flags),
        .characters = uikit.utf8(ui_key.msgSend(objc.c.id, "characters", .{})),
        .characters_ignoring_modifiers = uikit.utf8(
            ui_key.msgSend(objc.c.id, "charactersIgnoringModifiers", .{}),
        ),
        // UIKit repeats a held key as text, not as presses.
        .is_repeat = false,
    });
}

fn onInsertText(context: *anyopaque, text: objc.c.id) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(host.core.phase == .idle);
    assert(host.text_input_state.view.value == host.window.view.value);
    const value = uikit.readText(text, host.text_input_state.ingress);
    if (value.len > 0) host.insertText(value);
}

fn onDeleteBackward(context: *anyopaque) void {
    const host: *Host = @ptrCast(@alignCast(context));
    if (host.held_keys.isSet(@backingInt(input.KeyCode.delete))) return;
    host.text_input_state.delete();
}

/// Null shows the software keyboard; the empty view keeps it hidden.
fn onInputView(context: *anyopaque) objc.c.id {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(host.window.no_keyboard_view.value != null);
    return if (host.keyboard_wanted) null else host.window.no_keyboard_view.value;
}

/// The keyboard is moving: its overlap joins the safe area's bottom edge on this layout.
fn onKeyboardFrame(context: *anyopaque, frame: uikit.CGRect) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(frame.size.width >= 0);
    host.window.keyboard_frame = frame;
    host.applyLayout(host.window.readLayout());
}

fn mainTick(context: ?*anyopaque) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(context.?));
    host.tick_scheduled.store(false, .release);
    if (host.core.phase != .idle) return;
    host.tick_main(host.app, host.nowNs());
    assert(host.core.phase == .idle);
    if (host.core.quit_requested) host.ignoreQuit();
    host.syncKeyboard();
    host.frame_presenter.video.syncSleepIfDirty();
    const in_flight = host.core.frame_in_flight.load(.acquire);
    if (host.foreground.load(.seq_cst)) {
        host.render.updatePacing(in_flight, .{
            .deadline_ns = host.core.renderDeadlineNs(),
            .now_ns = host.nowNs(),
            .textures_demanded = host.core.texture_slots.demanded(),
            .pulse_change_ns = if (in_flight) null else host.frame_presenter.pulseChangeNs(),
        });
    }
    const pending = host.core.render_requested or host.core.queue.count > 0;
    if (pending and !in_flight) host.scheduleTick();
}

fn displayLinkTick(target: objc.c.id, _: objc.c.SEL, link: objc.c.id) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(metal_host.hostFromTarget(target) orelse return));
    // Announce the callback before reading the gate, and the background transition closes
    // the gate before reading this flag, so one of them always sees the other.
    host.presenting.store(true, .seq_cst);
    defer host.presenting.store(false, .seq_cst);
    if (!host.foreground.load(.seq_cst)) return;
    host.render.noteLinkTick();
    const result = host.frame_presenter.tick(link, host.nowNs());
    if (result.presented_built) _ = host.presented_count.fetchAdd(1, .release);
    if (result.wake_main) host.scheduleTick();
}

fn fallbackTick(context: ?*anyopaque) callconv(.c) void {
    const host: *Host = @ptrCast(@alignCast(context orelse return));
    host.presenting.store(true, .seq_cst);
    defer host.presenting.store(false, .seq_cst);
    if (!host.foreground.load(.seq_cst)) return;
    const result = host.frame_presenter.tickFallback(host.nowNs());
    if (result.presented_built) _ = host.presented_count.fetchAdd(1, .release);
    if (result.wake_main) host.scheduleTick();
}

fn draw(
    context: *anyopaque,
    packed_frame: *const core_window.PackedFrame,
    frame: *const records.Frame,
    clear: records.Color,
) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(frame.scale_factor > 0);
    // The scene can close the gate while this callback drains its last frame.
    assert(host.presenting.load(.seq_cst));
    host.frame_presenter.draw(packed_frame, frame, clear);
}

fn playSink(host: *Host) play.Sink {
    return .{
        .context = host,
        .touch = playTouch,
        .rotate = playRotate,
        .text = playText,
        .key = playKey,
    };
}

fn playText(context: *anyopaque, edit: play.Text, text: []const u8) void {
    const host: *Host = @ptrCast(@alignCast(context));
    switch (edit) {
        .commit => host.insertText(text),
        .mark => {
            const units = @import("text_offsets.zig").toUnits(text, @intCast(text.len));
            host.text_input_state.setMark(text, .{ .start = units, .end = units });
        },
        .unmark => host.window.view.msgSend(void, "unmarkText", .{}),
    }
}

/// A replayed key reaches core as a UIPress's would. Unlike a real press, an unclaimed
/// replayed key types nothing: scripts type text with `type`.
fn playKey(context: *anyopaque, down: bool, keystroke: Keystroke) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(keystroke.key != .unknown);
    host.setModifiers(keystroke.modifiers);
    _ = host.pressKey(down, .{
        .key = keystroke.key,
        .modifiers = keystroke.modifiers,
        .characters = null,
        .characters_ignoring_modifiers = null,
        .is_repeat = false,
    });
    if (!down) host.setModifiers(.{});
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

fn openUrl(_: *anyopaque, url: [:0]const u8) void {
    if (!open_url.open(url)) std.log.warn("iOS host: could not open {s}", .{url});
}
