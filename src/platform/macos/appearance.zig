//! The system's light or dark setting on macOS.
//!
//! The app object reports it. Windows cannot: the host pins each one to its theme, so that the
//! title bar matches the content, and a pinned window reports the pin.

const std = @import("std");
const objc = @import("objc");
const Appearance = @import("../../core/theme.zig").Appearance;

const assert = std.debug.assert;

const key_path = "effectiveAppearance";
const observer_ivar = "_gooeyAppearanceObserver";

pub fn read(app: objc.Object) Appearance {
    assert(app.value != null);
    const current = app.msgSend(objc.Object, key_path, .{});
    if (current.value == null) return .light;
    const name = current.msgSend(objc.Object, "name", .{});
    if (name.value == null) return .light;
    // The dark names, DarkAqua and its high-contrast and vibrant forms, all contain "Dark".
    const dark = name.msgSend(bool, "containsString:", .{nsString("Dark").value});
    return if (dark) .dark else .light;
}

/// Calls `changed` on the main thread each time the app's appearance changes. The address must
/// stay fixed between `start` and `stop`.
pub const Observer = struct {
    app: objc.Object,
    object: objc.Object,
    context: *anyopaque,
    changed: *const fn (context: *anyopaque, appearance: Appearance) void,

    pub const Options = struct {
        app: objc.Object,
        context: *anyopaque,
        changed: *const fn (context: *anyopaque, appearance: Appearance) void,
    };

    pub fn start(self: *Observer, options: Options) !void {
        assert(options.app.value != null);
        const object = (try observerClass()).msgSend(objc.Object, "new", .{});
        if (object.value == null) return error.ObserverCreationFailed;
        self.* = .{
            .app = options.app,
            .object = object,
            .context = options.context,
            .changed = options.changed,
        };
        const address = objc.Object.fromId(@as(objc.c.id, @ptrCast(@alignCast(self))));
        object.setInstanceVariable(observer_ivar, address);
        self.app.msgSend(void, "addObserver:forKeyPath:options:context:", .{
            object.value,
            nsString(key_path).value,
            @as(c_ulong, 0),
            @as(?*anyopaque, null),
        });
        assert(self.object.value != null);
    }

    pub fn stop(self: *Observer) void {
        assert(self.app.value != null);
        assert(self.object.value != null);
        self.app.msgSend(void, "removeObserver:forKeyPath:", .{
            self.object.value,
            nsString(key_path).value,
        });
        self.object.release();
        self.* = undefined;
    }
};

fn observerClass() !objc.Class {
    if (objc.getClass("GooeyAppearanceObserver")) |class| return class;
    const NSObject = objc.getClass("NSObject") orelse return error.ClassNotFound;
    const class = objc.allocateClassPair(NSObject, "GooeyAppearanceObserver") orelse
        return error.ClassAllocationFailed;
    if (!class.addIvar(observer_ivar)) return error.IvarAddFailed;
    if (!class.addMethod("observeValueForKeyPath:ofObject:change:context:", observeValue)) {
        return error.MethodAddFailed;
    }
    objc.registerClassPair(class);
    return class;
}

fn observeValue(
    object: objc.c.id,
    _: objc.c.SEL,
    _: objc.c.id,
    _: objc.c.id,
    _: objc.c.id,
    _: ?*anyopaque,
) callconv(.c) void {
    assert(object != null);
    const address = objc.Object.fromId(object).getInstanceVariable(observer_ivar);
    const self: *Observer = @ptrCast(@alignCast(address.value.?));
    assert(self.object.value == object);
    self.changed(self.context, read(self.app));
}

fn nsString(text: [*:0]const u8) objc.Object {
    const NSString = objc.getClass("NSString").?;
    return NSString.msgSend(objc.Object, "stringWithUTF8String:", .{text});
}

test "read and the observer follow the app's appearance" {
    // Pinning the app object stands in for the system switch: both change the value that KVO
    // reports. Restoring null hands the setting back to the system.
    const NSApplication = objc.getClass("NSApplication").?;
    const app = NSApplication.msgSend(objc.Object, "sharedApplication", .{});
    defer app.msgSend(void, "setAppearance:", .{@as(objc.c.id, null)});
    const Seen = struct {
        count: u32 = 0,
        last: ?Appearance = null,

        fn changed(context: *anyopaque, appearance: Appearance) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            self.last = appearance;
        }
    };
    var seen: Seen = .{};
    pin(app, "NSAppearanceNameAqua");
    try std.testing.expectEqual(Appearance.light, read(app));
    var observer: Observer = undefined;
    try observer.start(.{ .app = app, .context = &seen, .changed = Seen.changed });
    pin(app, "NSAppearanceNameDarkAqua");
    try std.testing.expectEqual(@as(?Appearance, .dark), seen.last);
    pin(app, "NSAppearanceNameAqua");
    try std.testing.expectEqual(@as(?Appearance, .light), seen.last);
    observer.stop();
    const count = seen.count;
    pin(app, "NSAppearanceNameDarkAqua");
    try std.testing.expectEqual(count, seen.count);
    try std.testing.expectEqual(Appearance.dark, read(app));
}

fn pin(app: objc.Object, name: [*:0]const u8) void {
    const NSAppearance = objc.getClass("NSAppearance").?;
    const value = NSAppearance.msgSend(objc.Object, "appearanceNamed:", .{nsString(name).value});
    assert(value.value != null);
    app.msgSend(void, "setAppearance:", .{value.value});
}
