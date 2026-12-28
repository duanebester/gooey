const std = @import("std");
const objc = @import("objc");

/// Opens `url` in the user's default app for its scheme.
pub fn open(url: [:0]const u8) bool {
    std.debug.assert(url.len > 0);
    const NSString = objc.getClass("NSString") orelse return false;
    const NSURL = objc.getClass("NSURL") orelse return false;
    const NSWorkspace = objc.getClass("NSWorkspace") orelse return false;
    const text = NSString.msgSend(objc.Object, "stringWithUTF8String:", .{url.ptr});
    if (text.value == null) return false;
    const target = NSURL.msgSend(objc.Object, "URLWithString:", .{text.value});
    if (target.value == null) return false;
    const workspace = NSWorkspace.msgSend(objc.Object, "sharedWorkspace", .{});
    return workspace.msgSend(bool, "openURL:", .{target.value});
}
