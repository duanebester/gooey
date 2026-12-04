const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = @import("c.zig").c;
const objc = @import("main.zig");

comptime {
    if (builtin.target.cpu.arch != .aarch64)
        @compileError("Gooey's Objective-C wrapper supports aarch64 (Apple Silicon) only");
}

pub fn MsgSend(comptime T: type) type {
    return struct {
        pub fn msgSend(
            target: T,
            comptime Return: type,
            sel_raw: anytype,
            args: anytype,
        ) Return {
            const is_object = Return == objc.Object;
            const RealReturn = if (is_object) c.id else Return;

            const sel: objc.Sel = switch (@TypeOf(sel_raw)) {
                objc.Sel => sel_raw,
                else => objc.sel(sel_raw),
            };

            const Fn = MsgSendFn(RealReturn, @TypeOf(target.value), @TypeOf(args));
            const msg_send_ptr: *const Fn = @ptrCast(@alignCast(&c.objc_msgSend));

            const unwrapped_args = buildUnwrappedArgs(args);
            const result = @call(.auto, msg_send_ptr, .{ target.value, sel.value } ++ unwrapped_args);

            if (!is_object) return result;
            return .{ .value = result };
        }
    };
}

fn MsgSendFn(
    comptime Return: type,
    comptime Target: type,
    comptime Args: type,
) type {
    const argsInfo = @typeInfo(Args).@"struct";
    assert(argsInfo.is_tuple);

    assert(@sizeOf(Target) == @sizeOf(c.id));

    var param_types: [argsInfo.field_types.len + 2]type = undefined;
    param_types[0] = Target;
    param_types[1] = c.SEL;
    for (argsInfo.field_types, 0..) |field_type, i| param_types[i + 2] = unwrapType(field_type);

    return @Fn(&param_types, &@splat(.{}), Return, .{ .@"callconv" = .c });
}

fn UnwrappedArgs(comptime Args: type) type {
    const field_types = @typeInfo(Args).@"struct".field_types;
    var types: [field_types.len]type = undefined;
    for (field_types, 0..) |field_type, i| types[i] = unwrapType(field_type);
    return @Tuple(&types);
}

fn unwrapType(comptime T: type) type {
    if (T == objc.Object) return c.id;
    if (WrappedType(T)) |Wrapped| return Wrapped;

    switch (@typeInfo(T)) {
        .int, .float, .bool, .void => {},
        .@"enum" => {},
        .pointer => {},
        .optional => |opt| {
            if (@typeInfo(opt.child) != .pointer)
                @compileError("msgSend: " ++ @typeName(T) ++ " — optional must wrap a pointer");
        },
        .@"struct" => |s| {
            if (s.layout != .@"extern" and s.layout != .@"packed")
                @compileError("msgSend: " ++ @typeName(T) ++ " — struct must be extern or packed");
        },
        .@"union" => |u| {
            if (u.layout != .@"extern")
                @compileError("msgSend: " ++ @typeName(T) ++ " — union must be extern");
        },
        else => @compileError("msgSend: " ++ @typeName(T) ++ " — not C-ABI compatible"),
    }

    return T;
}

/// The handle type a wrapper such as `objc.Object`, `objc.Class`, or `objc.Sel` carries,
/// or null when `T` is an ordinary argument. A wrapper is an auto-layout struct whose only
/// field is a pointer-sized `value`. Extern and packed structs are C values passed whole:
/// `CMTime` also starts with a pointer-sized `value`, and sending only that field handed
/// AVFoundation its tick count where it expected the struct.
fn WrappedType(comptime T: type) ?type {
    const info = switch (@typeInfo(T)) {
        .@"struct" => |info| info,
        else => return null,
    };
    if (info.layout != .auto) return null;
    if (info.field_names.len != 1) return null;
    if (!std.mem.eql(u8, info.field_names[0], "value")) return null;
    const Field = info.field_types[0];
    comptime assert(@sizeOf(Field) == @sizeOf(c.id));
    return Field;
}

inline fn buildUnwrappedArgs(args: anytype) UnwrappedArgs(@TypeOf(args)) {
    const field_types = @typeInfo(@TypeOf(args)).@"struct".field_types;
    var result: UnwrappedArgs(@TypeOf(args)) = undefined;
    inline for (field_types, 0..) |_, i| {
        result[i] = if (unwrapType(@TypeOf(args[i])) != @TypeOf(args[i]))
            args[i].value
        else
            args[i];
    }
    return result;
}

test "MsgSendFn builds the expected C function type" {
    const testing = std.testing;
    try testing.expectEqual(fn (
        c.id,
        c.SEL,
    ) callconv(.c) u64, MsgSendFn(u64, c.id, @TypeOf(.{})));
    try testing.expectEqual(fn (c.id, c.SEL, u16, u32) callconv(.c) u64, MsgSendFn(u64, c.id, @TypeOf(.{
        @as(u16, 0),
        @as(u32, 0),
    })));
}

/// Laid out like CoreMedia's `CMTime`: 24 bytes, not a homogeneous float aggregate, so
/// arm64 passes it by reference, and its first field is a pointer-sized `value`.
const TimeLike = extern struct { value: i64, timescale: i32, flags: u32, epoch: i64 };

comptime {
    assert(@sizeOf(TimeLike) == 24);
    assert(@sizeOf(@FieldType(TimeLike, "value")) == @sizeOf(c.id));
}

fn timeLikeChecksum(_: c.id, _: c.SEL, time: TimeLike) callconv(.c) i64 {
    assert(time.timescale > 0);
    return time.value * 1_000_000 + @as(i64, time.timescale) * 1_000 +
        @as(i64, time.flags) * 10 + time.epoch;
}

test "msgSend keeps object, class, and selector wrappers unwrapped to their handles" {
    try std.testing.expectEqual(c.id, unwrapType(objc.Object));
    try std.testing.expectEqual(c.Class, unwrapType(objc.Class));
    try std.testing.expectEqual(c.SEL, unwrapType(objc.Sel));
    try std.testing.expectEqual(TimeLike, unwrapType(TimeLike));
}

test "msgSend passes a CMTime-sized extern struct whole, not its value field" {
    // Methodology: register a class whose method folds every field of the struct into one
    // number, then send it through msgSend. Sending only `value` (the old wrapper
    // heuristic) or a truncated struct yields a different number or a crash.
    const class = objc.allocateClassPair(objc.getClass("NSObject"), "GooeyMsgSendTimeLike") orelse
        objc.getClass("GooeyMsgSendTimeLike").?;
    if (class.addMethod("checksum:", timeLikeChecksum)) objc.registerClassPair(class);
    const instance = class.msgSend(objc.Object, "new", .{});
    defer instance.msgSend(void, "release", .{});
    const time: TimeLike = .{ .value = 300, .timescale = 600, .flags = 3, .epoch = 7 };
    const checksum = instance.msgSend(i64, "checksum:", .{time});
    try std.testing.expectEqual(@as(i64, 300_000_000 + 600_000 + 30 + 7), checksum);
}
