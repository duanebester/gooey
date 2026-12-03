//! UIApplication with Gooey's runtime Objective-C classes: an app delegate that hands every
//! scene session a configuration naming Gooey's scene delegate, a UIWindowScene delegate
//! that passes the connecting scene to the host, and a UIView whose backing layer is a
//! CAMetalLayer.
//!
//! The classes are built with the Objective-C runtime at launch, so the app needs no
//! storyboard and no Objective-C sources; Info.plist only opts into the scene lifecycle.
//! The metal view class is where later input work adds the `touches…` overrides.

const std = @import("std");
const objc = @import("objc");
const uikit = @import("uikit.zig");

const assert = std.debug.assert;

pub const app_delegate_class_name = "GooeyAppDelegate";
pub const scene_delegate_class_name = "GooeySceneDelegate";
pub const metal_view_class_name = "GooeyMetalView";

/// What the scene delegate does when UIKit connects the app's single window scene.
pub const SceneConnect = struct {
    context: *anyopaque,
    connect: *const fn (context: *anyopaque, scene: objc.Object) void,
};

pub const IosPlatform = struct {
    /// Set once before `UIApplicationMain`; UIKit calls the delegates on the main thread,
    /// so the scene delegate reads it without synchronization.
    var scene_connect: ?SceneConnect = null;
    var scene_connected: bool = false;

    /// Registers Gooey's classes and runs UIApplicationMain, which never returns while the
    /// app runs: UIKit ends the process. `connect` runs once, on the main thread, when the
    /// window scene connects, before UIKit delivers any event or display-link callback.
    pub fn run(connect: SceneConnect) error{UIApplicationMainReturned}!void {
        assert(scene_connect == null);
        assert(@intFromPtr(connect.context) != 0);
        scene_connect = connect;
        registerClasses();
        const delegate_name = uikit.nsString(app_delegate_class_name);
        assert(delegate_name.value != null);
        // UIKit reads no launch arguments Gooey needs; argv only has to be a valid vector.
        var argv: [1:null]?[*:0]u8 = .{null};
        _ = uikit.UIApplicationMain(0, &argv, null, delegate_name.value);
        return error.UIApplicationMainReturned;
    }
};

fn registerClasses() void {
    assert(objc.getClass(metal_view_class_name) == null);
    assert(objc.getClass(scene_delegate_class_name) == null);
    const ui_view = objc.getClass("UIView").?;
    const view_class = objc.allocateClassPair(ui_view, metal_view_class_name).?;
    // `+layerClass` is a class method, so it lives on the metaclass.
    const view_meta: objc.Class = .{
        .value = objc.c.object_getClass(@ptrCast(view_class.value)),
    };
    assert(view_meta.addMethod("layerClass", metalViewLayerClass));
    objc.registerClassPair(view_class);

    const ui_responder = objc.getClass("UIResponder").?;
    const scene_class = objc.allocateClassPair(ui_responder, scene_delegate_class_name).?;
    assert(scene_class.addMethod("scene:willConnectToSession:options:", sceneWillConnect));
    addProtocol(scene_class, "UIWindowSceneDelegate");
    objc.registerClassPair(scene_class);

    const app_class = objc.allocateClassPair(ui_responder, app_delegate_class_name).?;
    assert(app_class.addMethod(
        "application:didFinishLaunchingWithOptions:",
        appDidFinishLaunching,
    ));
    assert(app_class.addMethod(
        "application:configurationForConnectingSceneSession:options:",
        appConfigurationForSession,
    ));
    addProtocol(app_class, "UIApplicationDelegate");
    objc.registerClassPair(app_class);
    assert(objc.getClass(scene_delegate_class_name) != null);
}

/// Declares conformance so `conformsToProtocol:` checks in UIKit pass; the protocols are
/// UIKit's own, so they exist at runtime.
fn addProtocol(class: objc.Class, name: [:0]const u8) void {
    const protocol = objc.getProtocol(name) orelse {
        std.log.warn("iOS platform: protocol {s} not found at runtime", .{name});
        return;
    };
    assert(objc.c.class_addProtocol(class.value, protocol.value) != 0);
}

fn metalViewLayerClass(_: objc.c.id, _: objc.c.SEL) callconv(.c) objc.c.id {
    const layer_class = objc.getClass("CAMetalLayer").?;
    return @ptrCast(layer_class.value);
}

fn appDidFinishLaunching(
    _: objc.c.id,
    _: objc.c.SEL,
    _: objc.c.id,
    _: objc.c.id,
) callconv(.c) objc.c.BOOL {
    // Windows come from the scene delegate; nothing is created here.
    assert(IosPlatform.scene_connect != null);
    assert(!IosPlatform.scene_connected);
    return 1;
}

/// Every scene session uses Gooey's scene delegate, so Info.plist names no class.
fn appConfigurationForSession(
    _: objc.c.id,
    _: objc.c.SEL,
    _: objc.c.id,
    session: objc.c.id,
    _: objc.c.id,
) callconv(.c) objc.c.id {
    assert(session != null);
    const role = objc.Object.fromId(session).msgSend(objc.c.id, "role", .{});
    assert(role != null);
    const configuration = objc.getClass("UISceneConfiguration").?.msgSend(
        objc.Object,
        "configurationWithName:sessionRole:",
        .{ uikit.nsString("Default").value, role },
    );
    assert(configuration.value != null);
    const delegate_class = objc.getClass(scene_delegate_class_name).?;
    configuration.msgSend(void, "setDelegateClass:", .{delegate_class.value});
    return configuration.value;
}

fn sceneWillConnect(
    _: objc.c.id,
    _: objc.c.SEL,
    scene: objc.c.id,
    _: objc.c.id,
    _: objc.c.id,
) callconv(.c) void {
    assert(scene != null);
    const window_scene_class = objc.getClass("UIWindowScene").?;
    const scene_object = objc.Object.fromId(scene);
    if (!scene_object.msgSend(bool, "isKindOfClass:", .{window_scene_class.value})) return;
    // Gooey on iOS has one window. Info.plist sets UIApplicationSupportsMultipleScenes to
    // false, so UIKit connects one window scene for the life of the process.
    assert(!IosPlatform.scene_connected);
    IosPlatform.scene_connected = true;
    const connect = IosPlatform.scene_connect.?;
    connect.connect(connect.context, scene_object);
}
