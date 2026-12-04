//! UIKit's shared plain-text pasteboard. Core supplies the buffer reserved from the
//! text budget. Paste converts at most that many UTF-16 units into it, with no Gooey
//! allocation or temporary UTF-8 string. Copy hands UIKit one bounded OS-owned snapshot.

const std = @import("std");
const objc = @import("objc");
const Clipboard = @import("../../core/clipboard.zig");

const assert = std.debug.assert;
const utf8_encoding: u32 = 0x08000100; // kCFStringEncodingUTF8
const Range = extern struct { location: isize, length: isize };

pub fn init() !Clipboard.Service {
    const UIPasteboard = objc.getClass("UIPasteboard") orelse return error.ClassNotFound;
    const pasteboard = UIPasteboard.msgSend(objc.Object, "generalPasteboard", .{});
    const object = pasteboard.value orelse return error.PasteboardUnavailable;
    const retained = pasteboard.msgSend(objc.Object, "retain", .{});
    assert(retained.value == object);
    return .{ .context = @ptrCast(object), .read = read, .write = write };
}

pub fn deinit(service: *const Clipboard.Service) void {
    assert(service.read == read);
    assert(service.write == write);
    objc.Object.fromId(service.context).release();
}

fn read(context: *anyopaque, out: []u8) u32 {
    assert(out.len > 0);
    assert(out.len <= std.math.maxInt(u32));
    const pasteboard = objc.Object.fromId(context);
    // Query only on Paste, so merely focusing or rendering a field cannot prompt.
    const string = pasteboard.msgSend(objc.c.id, "string", .{}) orelse return 0;
    const capacity: isize = @intCast(out.len);
    const length = CFStringGetLength(string);
    assert(length >= 0);
    // UTF-8 uses at least one byte per UTF-16 unit. Lossless conversion stops at the
    // last whole scalar when either this range or the output would split the next one.
    const range: Range = .{ .location = 0, .length = @min(length, capacity) };
    var used: isize = 0;
    const converted = CFStringGetBytes(string, range, utf8_encoding, 0, 0, out.ptr, capacity, &used);
    assert(converted <= range.length);
    assert(used >= 0);
    assert(used <= capacity);
    return @intCast(used);
}

fn write(context: *anyopaque, text: []const u8) void {
    assert(text.len <= std.math.maxInt(u32));
    assert(std.unicode.utf8ValidateSlice(text));
    const pasteboard = objc.Object.fromId(context);
    // UIKit may retain the value after this call; it cannot borrow core's reusable buffer.
    const string = CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), utf8_encoding, 0) orelse {
        std.log.warn("iOS clipboard: could not create a text snapshot", .{});
        return;
    };
    defer CFRelease(string);
    pasteboard.msgSend(void, "setString:", .{string});
}

extern "c" fn CFStringGetLength(*const anyopaque) isize;
extern "c" fn CFStringGetBytes(
    *const anyopaque,
    Range,
    u32,
    u8,
    u8,
    [*]u8,
    isize,
    *isize,
) isize;
extern "c" fn CFStringCreateWithBytes(
    ?*anyopaque,
    [*]const u8,
    isize,
    u32,
    u8,
) ?*anyopaque;
extern "c" fn CFRelease(*const anyopaque) void;
