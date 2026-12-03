//! iOS Simulator smoke test: the smallest UIKit + Metal program that proves the toolchain.
//!
//! It starts UIApplication through the Objective-C runtime, shows one UIView whose backing
//! layer is a CAMetalLayer, and clears one drawable to a solid color. It is not the iOS
//! platform port; it exists so `zig build ios-sim-smoke` can verify build, bundle, sign,
//! install, and launch end to end before `src/platform/ios/` grows real code.
//!
//! Resource sketch: one window, one view, one drawable, one command buffer, all created
//! once during `application:didFinishLaunchingWithOptions:`. Nothing allocates afterwards.

const std = @import("std");
const assert = std.debug.assert;
const objc = @import("objc");

/// Opaque `#2E9E6B`, a green that cannot be mistaken for UIKit's white or black defaults.
const clear_red: f64 = 0x2E.0 / 255.0;
const clear_green: f64 = 0x9E.0 / 255.0;
const clear_blue: f64 = 0x6B.0 / 255.0;

/// `MTLPixelFormatBGRA8Unorm`, the format every CAMetalLayer accepts.
const pixel_format_bgra8_unorm: u64 = 80;
/// `MTLLoadActionClear` and `MTLStoreActionStore`.
const load_action_clear: u64 = 2;
const store_action_store: u64 = 1;

const CGRect = extern struct { x: f64, y: f64, width: f64, height: f64 };
const CGSize = extern struct { width: f64, height: f64 };
const MTLClearColor = extern struct { red: f64, green: f64, blue: f64, alpha: f64 };

extern fn UIApplicationMain(
    argc: c_int,
    argv: [*][*:0]u8,
    principal_class_name: objc.c.id,
    delegate_class_name: objc.c.id,
) c_int;
extern fn MTLCreateSystemDefaultDevice() objc.c.id;

/// The window must outlive launch; UIKit only holds it weakly through the scene.
var window_retained: objc.c.id = null;

pub export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    assert(argc >= 1);

    register_classes();
    const delegate_name = nsstring("GooeySmokeAppDelegate");
    assert(delegate_name.value != null);
    // UIApplicationMain never returns while the app runs.
    return UIApplicationMain(argc, argv, null, delegate_name.value);
}

fn register_classes() void {
    const ui_view = objc.getClass("UIView").?;
    const view_class = objc.allocateClassPair(ui_view, "GooeySmokeMetalView").?;
    // `+layerClass` is a class method, so it lives on the metaclass.
    const view_meta: objc.Class = .{
        .value = objc.c.object_getClass(@ptrCast(view_class.value)),
    };
    assert(view_meta.addMethod("layerClass", metal_view_layer_class));
    objc.registerClassPair(view_class);

    const ns_object = objc.getClass("NSObject").?;
    const delegate_class = objc.allocateClassPair(ns_object, "GooeySmokeAppDelegate").?;
    assert(delegate_class.addMethod(
        "application:didFinishLaunchingWithOptions:",
        app_did_finish_launching,
    ));
    objc.registerClassPair(delegate_class);
}

fn metal_view_layer_class(_: objc.c.id, _: objc.c.SEL) callconv(.c) objc.c.id {
    const layer_class = objc.getClass("CAMetalLayer").?;
    return @ptrCast(layer_class.value);
}

fn app_did_finish_launching(
    _: objc.c.id,
    _: objc.c.SEL,
    _: objc.c.id,
    _: objc.c.id,
) callconv(.c) objc.c.BOOL {
    const screen = objc.getClass("UIScreen").?.msgSend(objc.Object, "mainScreen", .{});
    const bounds = screen.msgSend(CGRect, "bounds", .{});
    const scale = screen.msgSend(f64, "scale", .{});
    assert(bounds.width > 0);
    assert(scale >= 1);

    const window = alloc_init_frame("UIWindow", bounds);
    const view = alloc_init_frame("GooeySmokeMetalView", bounds);
    const controller = objc.getClass("UIViewController").?
        .msgSend(objc.Object, "alloc", .{}).msgSend(objc.Object, "init", .{});
    controller.msgSend(void, "setView:", .{view});
    window.msgSend(void, "setRootViewController:", .{controller});
    window.msgSend(void, "makeKeyAndVisible", .{});
    window_retained = window.value;

    const device = objc.Object.fromId(MTLCreateSystemDefaultDevice());
    assert(device.value != null);
    const layer = view.msgSend(objc.Object, "layer", .{});
    layer.msgSend(void, "setDevice:", .{device});
    layer.msgSend(void, "setPixelFormat:", .{pixel_format_bgra8_unorm});
    layer.msgSend(void, "setDrawableSize:", .{CGSize{
        .width = bounds.width * scale,
        .height = bounds.height * scale,
    }});
    clear_once(device, layer);
    return 1;
}

/// Encodes one render pass that only clears, then presents it.
fn clear_once(device: objc.Object, layer: objc.Object) void {
    assert(device.value != null);
    assert(layer.value != null);

    const drawable = layer.msgSend(objc.Object, "nextDrawable", .{});
    assert(drawable.value != null);
    const texture = drawable.msgSend(objc.Object, "texture", .{});

    const pass = objc.getClass("MTLRenderPassDescriptor").?
        .msgSend(objc.Object, "renderPassDescriptor", .{});
    const attachment = pass.msgSend(objc.Object, "colorAttachments", .{})
        .msgSend(objc.Object, "objectAtIndexedSubscript:", .{@as(u64, 0)});
    attachment.msgSend(void, "setTexture:", .{texture});
    attachment.msgSend(void, "setLoadAction:", .{load_action_clear});
    attachment.msgSend(void, "setStoreAction:", .{store_action_store});
    attachment.msgSend(void, "setClearColor:", .{MTLClearColor{
        .red = clear_red,
        .green = clear_green,
        .blue = clear_blue,
        .alpha = 1,
    }});

    const queue = device.msgSend(objc.Object, "newCommandQueue", .{});
    const buffer = queue.msgSend(objc.Object, "commandBuffer", .{});
    const encoder = buffer.msgSend(objc.Object, "renderCommandEncoderWithDescriptor:", .{pass});
    assert(encoder.value != null);
    encoder.msgSend(void, "endEncoding", .{});
    buffer.msgSend(void, "presentDrawable:", .{drawable});
    buffer.msgSend(void, "commit", .{});
}

fn alloc_init_frame(class_name: [:0]const u8, frame: CGRect) objc.Object {
    assert(frame.width > 0);
    assert(frame.height > 0);
    const object = objc.getClass(class_name).?
        .msgSend(objc.Object, "alloc", .{}).msgSend(objc.Object, "initWithFrame:", .{frame});
    assert(object.value != null);
    return object;
}

fn nsstring(text: [:0]const u8) objc.Object {
    assert(text.len > 0);
    return objc.getClass("NSString").?.msgSend(objc.Object, "stringWithUTF8String:", .{text.ptr});
}
