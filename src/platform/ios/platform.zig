//! UIApplication with Gooey's runtime Objective-C classes: an app delegate that hands every
//! scene session a configuration naming Gooey's scene delegate, a UIWindowScene delegate
//! that reports the scene's connection and its foreground and background transitions, and
//! a UIView backed by a CAMetalLayer that reports touches and layout.
//!
//! The classes are built with the Objective-C runtime at launch, so the app needs no
//! storyboard and no Objective-C sources; Info.plist only opts into the scene lifecycle.
//! UIKit calls every method here on the main thread, so the bindings below are read
//! without synchronization.

const std = @import("std");
const objc = @import("objc");
const uikit = @import("uikit.zig");

const assert = std.debug.assert;

pub const app_delegate_class_name = "GooeyAppDelegate";
pub const scene_delegate_class_name = "GooeySceneDelegate";
pub const metal_view_class_name = "GooeyMetalView";

/// What the scene delegate does as UIKit drives the app's single window scene.
pub const SceneEvents = struct {
    context: *anyopaque,
    /// Runs once, before UIKit delivers any event or display-link callback.
    connect: *const fn (context: *anyopaque, scene: objc.Object) void,
    /// The scene left the foreground: no GPU work may be committed until `foreground`.
    background: *const fn (context: *anyopaque) void,
    foreground: *const fn (context: *anyopaque) void,
};

pub const TouchPhase = enum { began, moved, ended, cancelled };
pub const PressPhase = enum { began, ended, cancelled };

/// What the metal view does with the touches, presses, text, and layout passes UIKit sends.
pub const ViewEvents = struct {
    context: *anyopaque,
    /// `touches` is the `NSSet` of `UITouch` that changed in `phase`.
    touches: *const fn (context: *anyopaque, phase: TouchPhase, touches: objc.Object) void,
    /// `presses` is the `NSSet` of `UIPress` that changed in `phase`. Returns whether Gooey
    /// consumed them; otherwise UIView's handling runs, which feeds UIKit's text system.
    presses: *const fn (context: *anyopaque, phase: PressPhase, presses: objc.Object) bool,
    /// `UIKeyInput`: committed text from the software keyboard or an unconsumed key press.
    insert_text: *const fn (context: *anyopaque, text: []const u8) void,
    /// `UIKeyInput`: the keyboard's delete key.
    delete_backward: *const fn (context: *anyopaque) void,
    /// The view to show in place of the software keyboard, or null for the keyboard.
    input_view: *const fn (context: *anyopaque) objc.c.id,
    /// The software keyboard will move to `frame`, in screen coordinates.
    keyboard_frame: *const fn (context: *anyopaque, frame: uikit.CGRect) void,
    /// The view's bounds, scale, or safe-area insets may have changed.
    layout: *const fn (context: *anyopaque) void,
};

pub const IosPlatform = struct {
    var scene_events: ?SceneEvents = null;
    var view_events: ?ViewEvents = null;
    var scene_connected: bool = false;

    /// Registers Gooey's classes and runs UIApplicationMain, which never returns while the
    /// app runs: UIKit ends the process.
    pub fn run(events: SceneEvents) error{UIApplicationMainReturned}!void {
        assert(scene_events == null);
        assert(@intFromPtr(events.context) != 0);
        scene_events = events;
        registerClasses();
        const delegate_name = uikit.nsString(app_delegate_class_name);
        assert(delegate_name.value != null);
        // UIKit reads no launch arguments Gooey needs; argv only has to be a valid vector.
        var argv: [1:null]?[*:0]u8 = .{null};
        _ = uikit.UIApplicationMain(0, &argv, null, delegate_name.value);
        return error.UIApplicationMainReturned;
    }

    /// Routes the metal view's touches and layout to the host; null unbinds them.
    pub fn bindView(events: ?ViewEvents) void {
        assert((view_events == null) != (events == null));
        view_events = events;
    }
};

fn registerClasses() void {
    assert(objc.getClass(metal_view_class_name) == null);
    assert(objc.getClass(scene_delegate_class_name) == null);
    registerViewClass();

    const ui_responder = objc.getClass("UIResponder").?;
    const scene_class = objc.allocateClassPair(ui_responder, scene_delegate_class_name).?;
    assert(scene_class.addMethod("scene:willConnectToSession:options:", sceneWillConnect));
    assert(scene_class.addMethod("sceneDidEnterBackground:", sceneDidEnterBackground));
    assert(scene_class.addMethod("sceneWillEnterForeground:", sceneWillEnterForeground));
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

fn registerViewClass() void {
    const ui_view = objc.getClass("UIView").?;
    const view_class = objc.allocateClassPair(ui_view, metal_view_class_name).?;
    // `+layerClass` is a class method, so it lives on the metaclass.
    const view_meta: objc.Class = .{
        .value = objc.c.object_getClass(@ptrCast(view_class.value)),
    };
    assert(view_meta.addMethod("layerClass", metalViewLayerClass));
    assert(view_class.addMethod("touchesBegan:withEvent:", touchesBegan));
    assert(view_class.addMethod("touchesMoved:withEvent:", touchesMoved));
    assert(view_class.addMethod("touchesEnded:withEvent:", touchesEnded));
    assert(view_class.addMethod("touchesCancelled:withEvent:", touchesCancelled));
    // The view has no subviews, so UIView's own layoutSubviews has nothing to lay out.
    assert(view_class.addMethod("layoutSubviews", viewLayout));
    assert(view_class.addMethod("safeAreaInsetsDidChange", viewLayout));
    assert(view_class.addMethod("keyboardWillChangeFrame:", keyboardWillChangeFrame));
    addKeyboardMethods(view_class, ui_view);
    objc.registerClassPair(view_class);
}

/// UIView's press handlers, which a press Gooey does not consume continues to: UIResponder
/// passes it along the responder chain and UIKit's text system turns it into text.
var super_presses: [3]*const PressHandler = undefined;
const PressHandler = fn (objc.c.id, objc.c.SEL, objc.c.id, objc.c.id) callconv(.c) void;
const press_selectors = [3][:0]const u8{
    "pressesBegan:withEvent:",
    "pressesEnded:withEvent:",
    "pressesCancelled:withEvent:",
};

/// Hardware keys arrive as presses. The software keyboard reaches the view through
/// `UIKeyInput`, the minimal text protocol: committed text and backspace, no caret, no
/// selection, no marked text. Full `UITextInput` grows from here: marked text maps onto
/// core's `composition` events as AppKit's `setMarkedText:` does, `selectedTextRange` and
/// `textInRange:` read the focused field through `Query.imeSelectedRange` and a text
/// snapshot query, `caretRectForPosition:` and `firstRectForRange:` come from
/// `Query.imeCursorRect`, and `UITextPosition` and `UITextRange` become runtime classes
/// holding UTF-16 offsets in a pool reserved at launch. That brings autocorrection,
/// dictation, CJK input, and the caret loupe, and lets the traits below turn back on.
fn addKeyboardMethods(view_class: objc.Class, ui_view: objc.Class) void {
    for (press_selectors, &super_presses) |name, *handler| {
        const imp = uikit.class_getMethodImplementation(ui_view.value, objc.sel(name).value);
        handler.* = @ptrCast(@alignCast(imp.?));
    }
    assert(view_class.addMethod(press_selectors[0], pressesBegan));
    assert(view_class.addMethod(press_selectors[1], pressesEnded));
    assert(view_class.addMethod(press_selectors[2], pressesCancelled));
    assert(view_class.addMethod("canBecomeFirstResponder", answerYes));
    assert(view_class.addMethod("inputView", inputView));
    assert(view_class.addMethod("insertText:", insertText));
    assert(view_class.addMethod("deleteBackward", deleteBackward));
    // Text fields own their content in core, so the keyboard may always offer delete.
    assert(view_class.addMethod("hasText", answerYes));
    assert(view_class.addMethod("autocorrectionType", autocorrectionType));
    assert(view_class.addMethod("autocapitalizationType", autocapitalizationType));
    // UIKit shows the software keyboard only for a first responder that conforms to
    // `UIKeyInput`, which UIKit itself registers.
    const key_input = objc.getProtocol("UIKeyInput").?;
    assert(objc.c.class_addProtocol(view_class.value, key_input.value) != 0);
}

/// Makes `view` receive keyboard frame changes; `unobserveKeyboard` undoes it.
pub fn observeKeyboard(view: objc.Object) void {
    assert(view.value != null);
    const center = objc.getClass("NSNotificationCenter").?
        .msgSend(objc.Object, "defaultCenter", .{});
    assert(center.value != null);
    center.msgSend(void, "addObserver:selector:name:object:", .{
        view.value,
        objc.sel("keyboardWillChangeFrame:").value,
        uikit.UIKeyboardWillChangeFrameNotification,
        @as(objc.c.id, null),
    });
}

pub fn unobserveKeyboard(view: objc.Object) void {
    assert(view.value != null);
    const center = objc.getClass("NSNotificationCenter").?
        .msgSend(objc.Object, "defaultCenter", .{});
    center.msgSend(void, "removeObserver:", .{view.value});
}

/// Declares conformance for `conformsToProtocol:` checks. The runtime registers a protocol
/// only once some binary references it, and UIKit calls delegates by `respondsToSelector:`,
/// so an unregistered protocol needs no conformance and is skipped.
fn addProtocol(class: objc.Class, name: [:0]const u8) void {
    const protocol = objc.getProtocol(name) orelse return;
    assert(objc.c.class_addProtocol(class.value, protocol.value) != 0);
}

fn metalViewLayerClass(_: objc.c.id, _: objc.c.SEL) callconv(.c) objc.c.id {
    const layer_class = objc.getClass("CAMetalLayer").?;
    return @ptrCast(layer_class.value);
}

fn deliverTouches(phase: TouchPhase, touches: objc.c.id) void {
    assert(touches != null);
    const events = IosPlatform.view_events orelse return;
    events.touches(events.context, phase, objc.Object.fromId(touches));
}

fn touchesBegan(_: objc.c.id, _: objc.c.SEL, touches: objc.c.id, _: objc.c.id) callconv(.c) void {
    deliverTouches(.began, touches);
}

fn touchesMoved(_: objc.c.id, _: objc.c.SEL, touches: objc.c.id, _: objc.c.id) callconv(.c) void {
    deliverTouches(.moved, touches);
}

fn touchesEnded(_: objc.c.id, _: objc.c.SEL, touches: objc.c.id, _: objc.c.id) callconv(.c) void {
    deliverTouches(.ended, touches);
}

fn touchesCancelled(
    _: objc.c.id,
    _: objc.c.SEL,
    touches: objc.c.id,
    _: objc.c.id,
) callconv(.c) void {
    deliverTouches(.cancelled, touches);
}

fn deliverPresses(phase: PressPhase, view: objc.c.id, presses: objc.c.id, event: objc.c.id) void {
    assert(view != null);
    assert(presses != null);
    const consumed = if (IosPlatform.view_events) |events|
        events.presses(events.context, phase, objc.Object.fromId(presses))
    else
        false;
    if (consumed) return;
    const handler = super_presses[@backingInt(phase)];
    handler(view, objc.sel(press_selectors[@backingInt(phase)]).value, presses, event);
}

fn pressesBegan(
    view: objc.c.id,
    _: objc.c.SEL,
    presses: objc.c.id,
    event: objc.c.id,
) callconv(.c) void {
    deliverPresses(.began, view, presses, event);
}

fn pressesEnded(
    view: objc.c.id,
    _: objc.c.SEL,
    presses: objc.c.id,
    event: objc.c.id,
) callconv(.c) void {
    deliverPresses(.ended, view, presses, event);
}

fn pressesCancelled(
    view: objc.c.id,
    _: objc.c.SEL,
    presses: objc.c.id,
    event: objc.c.id,
) callconv(.c) void {
    deliverPresses(.cancelled, view, presses, event);
}

fn answerYes(view: objc.c.id, _: objc.c.SEL) callconv(.c) objc.c.BOOL {
    assert(view != null);
    return 1;
}

fn autocorrectionType(view: objc.c.id, _: objc.c.SEL) callconv(.c) c_long {
    assert(view != null);
    return uikit.autocorrection_type_no;
}

fn autocapitalizationType(view: objc.c.id, _: objc.c.SEL) callconv(.c) c_long {
    assert(view != null);
    return uikit.autocapitalization_type_none;
}

fn inputView(view: objc.c.id, _: objc.c.SEL) callconv(.c) objc.c.id {
    assert(view != null);
    const events = IosPlatform.view_events orelse return null;
    return events.input_view(events.context);
}

fn insertText(view: objc.c.id, _: objc.c.SEL, text: objc.c.id) callconv(.c) void {
    assert(view != null);
    const events = IosPlatform.view_events orelse return;
    // The UTF-8 copy is autoreleased; the core queue copies it before this returns.
    const bytes = uikit.utf8(text) orelse return;
    events.insert_text(events.context, bytes);
}

fn deleteBackward(view: objc.c.id, _: objc.c.SEL) callconv(.c) void {
    assert(view != null);
    const events = IosPlatform.view_events orelse return;
    events.delete_backward(events.context);
}

fn keyboardWillChangeFrame(
    view: objc.c.id,
    _: objc.c.SEL,
    notification: objc.c.id,
) callconv(.c) void {
    assert(view != null);
    assert(notification != null);
    const events = IosPlatform.view_events orelse return;
    const info = objc.Object.fromId(notification).msgSend(objc.Object, "userInfo", .{});
    if (info.value == null) return;
    const value = info.msgSend(objc.Object, "objectForKey:", .{
        uikit.UIKeyboardFrameEndUserInfoKey,
    });
    if (value.value == null) return;
    events.keyboard_frame(events.context, value.msgSend(uikit.CGRect, "CGRectValue", .{}));
}

fn viewLayout(view: objc.c.id, _: objc.c.SEL) callconv(.c) void {
    assert(view != null);
    const events = IosPlatform.view_events orelse return;
    events.layout(events.context);
}

fn appDidFinishLaunching(
    _: objc.c.id,
    _: objc.c.SEL,
    _: objc.c.id,
    _: objc.c.id,
) callconv(.c) objc.c.BOOL {
    // Windows come from the scene delegate; nothing is created here.
    assert(IosPlatform.scene_events != null);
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
    const events = IosPlatform.scene_events.?;
    events.connect(events.context, scene_object);
}

fn sceneDidEnterBackground(_: objc.c.id, _: objc.c.SEL, scene: objc.c.id) callconv(.c) void {
    assert(scene != null);
    if (!IosPlatform.scene_connected) return;
    const events = IosPlatform.scene_events.?;
    events.background(events.context);
}

fn sceneWillEnterForeground(_: objc.c.id, _: objc.c.SEL, scene: objc.c.id) callconv(.c) void {
    assert(scene != null);
    if (!IosPlatform.scene_connected) return;
    const events = IosPlatform.scene_events.?;
    events.foreground(events.context);
}
