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

pub extern "c" fn UIApplicationMain(
    argc: c_int,
    argv: [*:null]?[*:0]u8,
    principal_class_name: objc.c.id,
    delegate_class_name: objc.c.id,
) c_int;

/// An autoreleased NSString; callers use it within the current autorelease scope.
pub fn nsString(text: [:0]const u8) objc.Object {
    assert(text.len > 0);
    const NSString = objc.getClass("NSString").?;
    const string = NSString.msgSend(objc.Object, "stringWithUTF8String:", .{text.ptr});
    assert(string.value != null);
    return string;
}
