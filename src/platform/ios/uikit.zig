//! The few UIKit and Core Graphics declarations the iOS platform calls directly. Everything
//! else goes through `objc.msgSend`.

const std = @import("std");
const objc = @import("objc");

const assert = std.debug.assert;

pub const CGPoint = extern struct { x: f64, y: f64 };
pub const CGSize = extern struct { width: f64, height: f64 };
pub const CGRect = extern struct { origin: CGPoint, size: CGSize };
pub const UIEdgeInsets = extern struct { top: f64, left: f64, bottom: f64, right: f64 };

/// Foundation's fast-enumeration cursor: `countByEnumeratingWithState:objects:count:`
/// fills `items_ptr` with up to `count` objects without allocating.
pub const NSFastEnumerationState = extern struct {
    state: c_ulong,
    items_ptr: ?[*]objc.c.id,
    mutations_ptr: ?*c_ulong,
    extra: [5]c_ulong,
};

/// `UIInterfaceOrientationMask` bits.
pub const orientation_mask_portrait: c_ulong = 1 << 1;
pub const orientation_mask_landscape_right: c_ulong = 1 << 3;

comptime {
    assert(@sizeOf(CGRect) == 32);
    assert(@sizeOf(CGSize) == 16);
    assert(@sizeOf(UIEdgeInsets) == 32);
    assert(@sizeOf(NSFastEnumerationState) == 64);
}

/// `MTLPixelFormatBGRA8Unorm`, the format the shared Metal renderer's pipelines target.
pub const pixel_format_bgra8_unorm: u64 = 80;

/// `UITextAutocorrectionTypeNo` and `UITextAutocapitalizationTypeNone`: without
/// `UITextInput` the keyboard cannot see the text around the caret, so it could only guess.
pub const autocorrection_type_no: c_long = 1;
pub const autocapitalization_type_none: c_long = 0;

pub extern "c" const UIKeyboardWillChangeFrameNotification: objc.c.id;
pub extern "c" const UIKeyboardFrameEndUserInfoKey: objc.c.id;

/// The implementation a class's instances run for `selector`; a subclass calls its
/// superclass's this way, as `[super ...]` does in Objective-C.
pub extern "c" fn class_getMethodImplementation(
    class: objc.c.Class,
    selector: objc.c.SEL,
) ?*const anyopaque;

pub extern "c" fn UIApplicationMain(
    argc: c_int,
    argv: [*:null]?[*:0]u8,
    principal_class_name: objc.c.id,
    delegate_class_name: objc.c.id,
) c_int;

/// The UTF-8 bytes of `string`, an NSString, or null when it is nil or empty. The bytes
/// are autoreleased: copy them before the current autorelease scope ends.
pub fn utf8(string: objc.c.id) ?[]const u8 {
    if (string == null) return null;
    const object = objc.Object.fromId(string);
    const text = object.msgSend(?[*:0]const u8, "UTF8String", .{}) orelse return null;
    const bytes = std.mem.span(text);
    if (bytes.len == 0) return null;
    assert(std.unicode.utf8ValidateSlice(bytes));
    return bytes;
}

/// An autoreleased NSString; callers use it within the current autorelease scope.
pub fn nsString(text: [:0]const u8) objc.Object {
    assert(text.len > 0);
    const NSString = objc.getClass("NSString").?;
    const string = NSString.msgSend(objc.Object, "stringWithUTF8String:", .{text.ptr});
    assert(string.value != null);
    return string;
}
