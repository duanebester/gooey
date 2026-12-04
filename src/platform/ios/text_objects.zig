//! Objective-C objects returned to UIKit may outlive the call that produced them. Each
//! lease is immutable and ARC controls its lifetime. The last release clears weak refs
//! and returns the slot, but cannot free or grow the backing storage.

const std = @import("std");
const objc = @import("objc");
const offsets = @import("text_offsets.zig");
const geometry = @import("text_geometry.zig");
const uikit = @import("uikit.zig");

const assert = std.debug.assert;
const Id = objc.c.id;
const Sel = objc.c.SEL;

// At most 512 positions and 256 ranges can be in UIKit's hands simultaneously (including
// autoreleased temporaries). An instance has no ivars and reserves at most 64 OS bytes.
const position_count_max: u32 = 512;
const range_count_max: u32 = 256;
const instance_bytes_max: u32 = 64;
const instance_alignment_bytes: u8 = 16;

pub const Position = struct { document: u64, offset: u32 };
pub const Range = struct { document: u64, offsets: offsets.Range };

const Positions = Pool(Position, position_count_max);
const Ranges = Pool(Range, range_count_max);
const Rects = Pool(geometry.Selection, 4 * geometry.selection_row_count_max);

pub const static_reserved_bytes = Positions.static_reserved_bytes + Ranges.static_reserved_bytes +
    Rects.static_reserved_bytes;

pub fn register() void {
    const position_class = Positions.allocateClass("UITextPosition", "GooeyTextPosition");
    objc.registerClassPair(position_class);

    const range_class = Ranges.allocateClass("UITextRange", "GooeyTextRange");
    assert(range_class.addMethod("start", rangeStart));
    assert(range_class.addMethod("end", rangeEnd));
    assert(range_class.addMethod("isEmpty", rangeIsEmpty));
    objc.registerClassPair(range_class);

    const rect_class = Rects.allocateClass("UITextSelectionRect", "GooeyTextSelectionRect");
    assert(rect_class.addMethod("rect", selectionBounds));
    assert(rect_class.addMethod("containsStart", selectionContainsStart));
    assert(rect_class.addMethod("containsEnd", selectionContainsEnd));
    assert(rect_class.addMethod("isVertical", selectionIsVertical));
    assert(rect_class.addMethod("writingDirection", selectionWritingDirection));
    objc.registerClassPair(rect_class);
}

pub const position = Positions.make;
pub const range = Ranges.make;
pub const readPosition = Positions.read;
pub const readRange = Ranges.read;

pub fn rects(values: []const geometry.Selection) Id {
    assert(values.len > 0);
    assert(values.len <= geometry.selection_row_count_max);
    var items: [geometry.selection_row_count_max]Id = undefined;
    for (values, items[0..values.len]) |value, *item| item.* = Rects.make(value);
    // UIKit retains the array independently of later geometry queries.
    return objc.getClass("NSArray").?.msgSend(
        Id,
        "arrayWithObjects:count:",
        .{ &items, values.len },
    );
}

fn selectionBounds(object: Id, _: Sel) callconv(.c) uikit.CGRect {
    return Rects.read(object).?.bounds;
}

fn selectionContainsStart(object: Id, _: Sel) callconv(.c) objc.c.BOOL {
    return @intFromBool(Rects.read(object).?.start);
}

fn selectionContainsEnd(object: Id, _: Sel) callconv(.c) objc.c.BOOL {
    return @intFromBool(Rects.read(object).?.end);
}

fn selectionIsVertical(_: Id, _: Sel) callconv(.c) objc.c.BOOL {
    return 0;
}

fn selectionWritingDirection(_: Id, _: Sel) callconv(.c) c_long {
    return 0;
}

fn rangeStart(object: Id, _: Sel) callconv(.c) Id {
    const value = readRange(object).?;
    return position(.{ .document = value.document, .offset = value.offsets.start });
}

fn rangeEnd(object: Id, _: Sel) callconv(.c) Id {
    const value = readRange(object).?;
    return position(.{ .document = value.document, .offset = value.offsets.end });
}

fn rangeIsEmpty(object: Id, _: Sel) callconv(.c) objc.c.BOOL {
    const value = readRange(object).?;
    assert(value.offsets.start <= value.offsets.end);
    return @intFromBool(value.offsets.start == value.offsets.end);
}

fn Pool(comptime Value: type, comptime count_max: u32) type {
    return struct {
        const Slot = struct {
            object: [instance_bytes_max]u8 align(instance_alignment_bytes),
            payload: Value,
            used: std.atomic.Value(bool),
        };

        var slots: [count_max]Slot = @splat(.{
            .object = @splat(0),
            .payload = undefined,
            .used = .init(false),
        });
        var class: objc.c.Class = null;
        var next: u32 = 0;

        const static_reserved_bytes =
            @sizeOf(@TypeOf(slots)) + @sizeOf(@TypeOf(class)) + @sizeOf(@TypeOf(next));

        fn allocateClass(superclass: [:0]const u8, name: [:0]const u8) objc.Class {
            assert(class == null);
            const subclass = objc.allocateClassPair(objc.getClass(superclass).?, name).?;
            const bytes = class_getInstanceSize(subclass.value);
            assert(bytes >= @sizeOf(usize));
            assert(bytes <= instance_bytes_max);
            assert(subclass.addMethod("dealloc", dealloc));
            assert(subclass.addMethod("copyWithZone:", copy));
            class = subclass.value;
            return subclass;
        }

        fn make(payload: Value) Id {
            assert(class != null);
            assert(next < slots.len);
            // Claims are main-thread only; ARC can return a slot on a different queue.
            for (0..count_max) |_| {
                const slot = &slots[next];
                next = (next + 1) % count_max;
                if (slot.used.load(.acquire)) continue;
                slot.payload = payload;
                slot.used.store(true, .release);
                const object = objc_constructInstance(class, &slot.object);
                assert(object != null);
                return objc_autorelease(object);
            }
            std.debug.panic("iOS UITextInput {s} pool: capacity {d}, requested 1 more", .{
                @typeName(Value), count_max,
            });
        }

        fn read(object: Id) ?Value {
            if (object == null) return null;
            if (objc.c.object_getClass(object) != class) return null;
            const slot = slotOf(object);
            assert(slot.used.load(.acquire));
            return slot.payload;
        }

        fn slotOf(object: Id) *Slot {
            assert(object != null);
            const bytes: *align(instance_alignment_bytes) [instance_bytes_max]u8 =
                @ptrCast(@alignCast(object));
            const slot: *Slot = @fieldParentPtr("object", bytes);
            assert(@intFromPtr(slot) >= @intFromPtr(&slots));
            assert(@intFromPtr(slot) < @intFromPtr(&slots) + @sizeOf(@TypeOf(slots)));
            return slot;
        }

        fn copy(object: Id, _: Sel, _: ?*anyopaque) callconv(.c) Id {
            assert(slotOf(object).used.load(.acquire));
            return objc_retain(object);
        }

        fn dealloc(object: Id, _: Sel) callconv(.c) void {
            const slot = slotOf(object);
            assert(slot.used.load(.acquire));
            // NSObject's dealloc would free our reserved bytes instead of returning the slot.
            const destroyed = objc_destructInstance(object);
            assert(@intFromPtr(destroyed) == @intFromPtr(&slot.object));
            @memset(&slot.object, 0);
            slot.payload = std.mem.zeroes(Value);
            slot.used.store(false, .release);
        }
    };
}

extern "c" fn class_getInstanceSize(objc.c.Class) usize;
extern "c" fn objc_constructInstance(objc.c.Class, *anyopaque) Id;
extern "c" fn objc_destructInstance(Id) ?*anyopaque;
extern "c" fn objc_autorelease(Id) Id;
extern "c" fn objc_retain(Id) Id;
