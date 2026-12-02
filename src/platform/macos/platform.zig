const std = @import("std");
const assert = std.debug.assert;
const objc = @import("objc");
const appkit = @import("appkit.zig");
const menu_bar_mod = @import("menu_bar.zig");

pub const MenuBar = menu_bar_mod.MenuBar;
pub const MenuBarOptions = MenuBar.Options;

extern "c" fn pthread_main_np() c_int;

extern "c" var NSDefaultRunLoopMode: *anyopaque;

fn getDistantFuture() objc.Object {
    const NSDate = objc.getClass("NSDate") orelse unreachable;
    return NSDate.msgSend(objc.Object, "distantFuture", .{});
}

const ae_core_event_class: u32 = 0x61657674;
const ae_quit_application: u32 = 0x71756974;

var quit_handler_class: ?objc.Class = null;

pub const MacPlatform = struct {
    app: objc.Object,
    running: bool,

    quit_handler: objc.Object,
    quit_window: ?objc.Object,
    quit_suspension: ?*const anyopaque,

    loop_turn_callback: ?LoopTurnCallback = null,

    menu_bar: ?*MenuBar,
    menu_bar_storage: MenuBar,

    const Self = @This();

    pub const LoopTurnCallback = *const fn (*Self) void;

    pub fn initInPlace(self: *Self) !void {
        assert(@intFromPtr(self) != 0);

        const NSApp = objc.getClass("NSApplication") orelse return error.ClassNotFound;
        const app = NSApp.msgSend(objc.Object, "sharedApplication", .{});
        if (app.value == null) return error.ApplicationUnavailable;

        _ = app.msgSend(bool, "setActivationPolicy:", .{@as(i64, 0)});
        try disableInjectedMenuItems();

        const handler_class = try registerQuitHandlerClass();
        const handler = handler_class.msgSend(objc.Object, "alloc", .{})
            .msgSend(objc.Object, "init", .{});
        if (handler.value == null) return error.QuitHandlerUnavailable;
        const self_id: objc.c.id = @ptrCast(self);
        handler.setInstanceVariable("_gooeyPlatform", objc.Object.fromId(self_id));

        self.app = app;
        self.running = false;
        self.loop_turn_callback = null;
        self.quit_handler = handler;
        self.quit_window = null;
        self.quit_suspension = null;
        self.menu_bar = null;

        assert(self.app.value != null);
        assert(!self.running);
    }

    pub fn deinit(self: *Self) void {
        assert(self.app.value != null);
        assert(self.menu_bar == null);
        self.running = false;
        const manager = appleEventManager();
        if (self.quit_suspension) |suspension| {
            manager.msgSend(void, "resumeWithSuspensionID:", .{suspension});
            self.quit_suspension = null;
        }
        manager.msgSend(void, "removeEventHandlerForEventClass:andEventID:", .{
            ae_core_event_class,
            ae_quit_application,
        });
        self.quit_handler.release();
        assert(!self.running);
        assert(self.quit_suspension == null);
    }

    pub fn setLoopTurnCallback(self: *Self, callback: ?LoopTurnCallback) void {
        self.loop_turn_callback = callback;
    }

    pub fn run(self: *Self) void {
        assert(self.app.value != null);
        assert(!self.running);

        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();

        self.running = true;

        _ = self.app.msgSend(void, "activateIgnoringOtherApps:", .{true});

        _ = self.app.msgSend(void, "finishLaunching", .{});
        const install = "setEventHandler:andSelector:forEventClass:andEventID:";
        appleEventManager().msgSend(void, install, .{
            self.quit_handler.value,
            objc.sel("handleQuitEvent:withReplyEvent:"),
            ae_core_event_class,
            ae_quit_application,
        });

        while (self.running) {
            const inner_pool = objc.AutoreleasePool.init();
            defer inner_pool.deinit();

            const event = self.app.msgSend(
                ?*anyopaque,
                "nextEventMatchingMask:untilDate:inMode:dequeue:",
                .{
                    @as(u64, 0xFFFFFFFFFFFFFFFF),
                    getDistantFuture().value,
                    NSDefaultRunLoopMode,
                    true,
                },
            );

            if (event) |e| {
                self.app.msgSend(void, "sendEvent:", .{e});
                self.app.msgSend(void, "updateWindows", .{});
            }

            if (self.loop_turn_callback) |on_turn| on_turn(self);
        }
    }

    pub fn quit(self: *Self) void {
        assert(self.app.value != null);

        self.running = false;
        assert(!self.isRunning());

        self.postWakeEvent();
    }

    pub fn postWakeEvent(self: *Self) void {
        const NSEvent = objc.getClass("NSEvent") orelse return;
        const ns_event_type_application_defined: u64 = 15;
        const event = NSEvent.msgSend(
            objc.Object,
            "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:" ++
                "subtype:data1:data2:",
            .{
                ns_event_type_application_defined,
                appkit.NSPoint{ .x = 0, .y = 0 },
                @as(u64, 0),
                @as(f64, 0),
                @as(i64, 0),
                @as(objc.c.id, null),
                @as(i16, 0),
                @as(i64, 0),
                @as(i64, 0),
            },
        );
        assert(event.value != null);
        self.app.msgSend(void, "postEvent:atStart:", .{ event.value, true });
    }

    /// Builds every native menu from the app's comptime menu table (`MenuBar`); runs once,
    /// during initialization, after the main window exists.
    pub fn installMainMenu(
        self: *Self,
        gpa: std.mem.Allocator,
        options: *const MenuBarOptions,
    ) !void {
        assert(self.app.value != null);
        assert(self.menu_bar == null);
        assert(options.app.value == self.app.value);
        try self.menu_bar_storage.initInPlace(gpa, options);
        self.menu_bar = &self.menu_bar_storage;
        self.quit_window = options.quit_window;
        assert(self.menu_bar.?.entries.len == options.entries.len);
    }

    pub fn deinitMainMenu(self: *Self, gpa: std.mem.Allocator) void {
        const menu_bar = self.menu_bar orelse return;
        menu_bar.deinit(gpa);
        self.menu_bar = null;
        self.quit_window = null;
        assert(self.menu_bar == null);
    }

    fn handleQuitEvent(
        handler: objc.c.id,
        _: objc.c.SEL,
        _: objc.c.id,
        _: objc.c.id,
    ) callconv(.c) void {
        const ptr = objc.Object.fromId(handler).getInstanceVariable("_gooeyPlatform");
        const self: *Self = @ptrCast(@alignCast(ptr.value orelse return));
        assert(self.app.value != null);
        if (self.quit_suspension != null) return;
        self.quit_suspension = appleEventManager().msgSend(
            ?*const anyopaque,
            "suspendCurrentAppleEvent",
            .{},
        );
        assert(self.quit_suspension != null);
        if (self.app.msgSend(objc.c.id, "modalWindow", .{}) != null) {
            self.app.msgSend(void, "stopModal", .{});
        }
        const window = self.quit_window orelse return self.quit();
        window.msgSend(void, "performSelector:withObject:afterDelay:", .{
            objc.sel("performClose:"),
            @as(objc.c.id, null),
            @as(f64, 0),
        });
    }

    pub fn isRunning(self: *const Self) bool {
        assert(self.app.value != null);
        return self.running;
    }

    /// AppKit adds items the app never declared: "Show Tab Bar" and "Show All Tabs" for
    /// window tabbing, which Gooey does not support and which would merge its windows, and
    /// "Enter Full Screen" at the end of any menu titled "View". That last item carries an
    /// icon, so AppKit indents every title in its section to match, misaligning the app's
    /// own items. The menu bar shows exactly what `Config.menus` declares.
    fn disableInjectedMenuItems() !void {
        const NSWindow = objc.getClass("NSWindow") orelse return error.ClassNotFound;
        NSWindow.msgSend(void, "setAllowsAutomaticWindowTabbing:", .{false});
        assert(!NSWindow.msgSend(bool, "allowsAutomaticWindowTabbing", .{}));
        const NSUserDefaults = objc.getClass("NSUserDefaults") orelse return error.ClassNotFound;
        const NSDictionary = objc.getClass("NSDictionary") orelse return error.ClassNotFound;
        const NSNumber = objc.getClass("NSNumber") orelse return error.ClassNotFound;
        const NSString = objc.getClass("NSString") orelse return error.ClassNotFound;
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const key = NSString.msgSend(objc.c.id, "stringWithUTF8String:", .{
            @as([*:0]const u8, "NSFullScreenMenuItemEverywhere"),
        });
        const no = NSNumber.msgSend(objc.c.id, "numberWithBool:", .{false});
        assert(key != null);
        assert(no != null);
        const defaults = NSDictionary.msgSend(objc.c.id, "dictionaryWithObject:forKey:", .{
            no,
            key,
        });
        const standard = NSUserDefaults.msgSend(objc.Object, "standardUserDefaults", .{});
        standard.msgSend(void, "registerDefaults:", .{defaults});
    }

    fn appleEventManager() objc.Object {
        const NSAppleEventManager = objc.getClass("NSAppleEventManager") orelse unreachable;
        return NSAppleEventManager.msgSend(objc.Object, "sharedAppleEventManager", .{});
    }

    fn registerQuitHandlerClass() !objc.Class {
        if (quit_handler_class) |class| return class;
        const NSObject = objc.getClass("NSObject") orelse return error.ClassNotFound;
        var class = objc.allocateClassPair(NSObject, "GooeyQuitHandler") orelse
            return error.ClassAllocationFailed;
        if (!class.addIvar("_gooeyPlatform")) return error.IvarAddFailed;
        if (!class.addMethod("handleQuitEvent:withReplyEvent:", handleQuitEvent)) {
            return error.MethodAddFailed;
        }
        objc.registerClassPair(class);
        quit_handler_class = class;
        return class;
    }

    pub fn lockRenderThreads(self: *Self) void {
        assert(self.app.value != null);
        assert(pthread_main_np() != 0);
    }

    pub fn unlockRenderThreads(self: *Self) void {
        assert(self.app.value != null);
        assert(pthread_main_np() != 0);
    }
};
