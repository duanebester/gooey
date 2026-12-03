//! The few UIKit and Core Graphics declarations the iOS platform calls directly. Everything
//! else goes through `objc.msgSend`.

const std = @import("std");
const objc = @import("objc");

const assert = std.debug.assert;

pub const CGPoint = extern struct { x: f64, y: f64 };
pub const CGSize = extern struct { width: f64, height: f64 };
pub const CGRect = extern struct { origin: CGPoint, size: CGSize };

comptime {
    assert(@sizeOf(CGRect) == 32);
    assert(@sizeOf(CGSize) == 16);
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
