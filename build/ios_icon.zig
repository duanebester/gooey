//! Host tool: resize one square source into the iPhone and iPad bundle icons. ImageIO
//! writes opaque PNGs; transparent source pixels blend onto Gooey's dark icon backing.

const std = @import("std");
const assert = std.debug.assert;
const Rect = extern struct { x: f64, y: f64, width: f64, height: f64 };
const input_edge_pixels_max = 4096;
const icon_count = 4;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 + 2 * icon_count) return error.InvalidIconArguments;

    const url = try fileUrl(args[1]);
    defer CFRelease(url);

    const source = CGImageSourceCreateWithURL(url, null) orelse return error.InvalidIconSource;
    defer CFRelease(source);

    const image = CGImageSourceCreateImageAtIndex(source, 0, null) orelse
        return error.InvalidIconSource;
    defer CFRelease(image);

    const edge = CGImageGetWidth(image);
    if (edge == 0 or edge > input_edge_pixels_max or edge != CGImageGetHeight(image)) {
        return error.IconMustBeSquareAndAtMost4096Pixels;
    }
    for (0..icon_count) |index| {
        const size = try std.fmt.parseInt(u32, args[2 + index * 2], 10);
        if (size == 0 or size > 1024) return error.InvalidIconSize;
        try writeIcon(image, size, args[3 + index * 2]);
    }
}

fn writeIcon(source: *anyopaque, edge_pixels: u32, path: []const u8) !void {
    assert(edge_pixels > 0);
    assert(edge_pixels <= 1024);

    const color_space = CGColorSpaceCreateDeviceRGB() orelse return error.IconColorSpace;
    defer CFRelease(color_space);

    // kCGImageAlphaNoneSkipLast: use an RGBX backing store, not an alpha channel.
    const context = CGBitmapContextCreate(
        null,
        edge_pixels,
        edge_pixels,
        8,
        edge_pixels * 4,
        color_space,
        5,
    ) orelse return error.IconContext;
    defer CFRelease(context);

    const edge: f64 = @floatFromInt(edge_pixels);
    const bounds: Rect = .{ .x = 0, .y = 0, .width = edge, .height = edge };
    CGContextSetRGBFillColor(context, 0.08, 0.09, 0.12, 1);
    CGContextFillRect(context, bounds);
    CGContextSetInterpolationQuality(context, 3); // kCGInterpolationHigh
    CGContextDrawImage(context, bounds, source);

    const image = CGBitmapContextCreateImage(context) orelse return error.IconImage;
    defer CFRelease(image);

    const url = try fileUrl(path);
    defer CFRelease(url);

    const png = CFStringCreateWithCString(null, "public.png", 0x08000100) orelse
        return error.IconPngType;
    defer CFRelease(png);

    const destination = CGImageDestinationCreateWithURL(url, png, 1, null) orelse
        return error.IconDestination;
    defer CFRelease(destination);

    CGImageDestinationAddImage(destination, image, null);
    if (CGImageDestinationFinalize(destination) == 0) return error.IconWrite;
}

fn fileUrl(path: []const u8) !*anyopaque {
    assert(path.len > 0);
    assert(path.len < std.Io.Dir.max_path_bytes);
    return CFURLCreateFromFileSystemRepresentation(null, path.ptr, @intCast(path.len), 0) orelse
        error.IconPath;
}

extern "c" fn CFRelease(value: *anyopaque) void;
extern "c" fn CFStringCreateWithCString(?*anyopaque, [*:0]const u8, u32) ?*anyopaque;
extern "c" fn CFURLCreateFromFileSystemRepresentation(
    ?*anyopaque,
    [*]const u8,
    isize,
    u8,
) ?*anyopaque;
extern "c" fn CGImageSourceCreateWithURL(*anyopaque, ?*anyopaque) ?*anyopaque;
extern "c" fn CGImageSourceCreateImageAtIndex(*anyopaque, usize, ?*anyopaque) ?*anyopaque;
extern "c" fn CGImageGetWidth(*anyopaque) usize;
extern "c" fn CGImageGetHeight(*anyopaque) usize;
extern "c" fn CGColorSpaceCreateDeviceRGB() ?*anyopaque;
extern "c" fn CGBitmapContextCreate(
    ?*anyopaque,
    usize,
    usize,
    usize,
    usize,
    *anyopaque,
    u32,
) ?*anyopaque;
extern "c" fn CGBitmapContextCreateImage(*anyopaque) ?*anyopaque;
extern "c" fn CGContextSetRGBFillColor(*anyopaque, f64, f64, f64, f64) void;
extern "c" fn CGContextFillRect(*anyopaque, Rect) void;
extern "c" fn CGContextSetInterpolationQuality(*anyopaque, c_int) void;
extern "c" fn CGContextDrawImage(*anyopaque, Rect, *anyopaque) void;
extern "c" fn CGImageDestinationCreateWithURL(*anyopaque, *anyopaque, usize, ?*anyopaque) ?*anyopaque;
extern "c" fn CGImageDestinationAddImage(*anyopaque, *anyopaque, ?*anyopaque) void;
extern "c" fn CGImageDestinationFinalize(*anyopaque) u8;
