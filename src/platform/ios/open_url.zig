const std = @import("std");
const objc = @import("objc");

/// Asks iOS to open `url` in the user's default app for its scheme. The answer arrives later
/// and only through a block, so a true result means the request was sent.
pub fn open(url: [:0]const u8) bool {
    std.debug.assert(url.len > 0);
    const NSString = objc.getClass("NSString") orelse return false;
    const NSURL = objc.getClass("NSURL") orelse return false;
    const NSDictionary = objc.getClass("NSDictionary") orelse return false;
    const UIApplication = objc.getClass("UIApplication") orelse return false;
    const text = NSString.msgSend(objc.Object, "stringWithUTF8String:", .{url.ptr});
    if (text.value == null) return false;
    const target = NSURL.msgSend(objc.Object, "URLWithString:", .{text.value});
    if (target.value == null) return false;
    const options = NSDictionary.msgSend(objc.Object, "dictionary", .{});
    const application = UIApplication.msgSend(objc.Object, "sharedApplication", .{});
    application.msgSend(void, "openURL:options:completionHandler:", .{
        target.value,
        options.value,
        @as(objc.c.id, null),
    });
    return true;
}
