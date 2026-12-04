//! UIKit counts UTF-16 units; the text engine can edit only at UTF-8 scalar boundaries.
//! Each conversion walks at most the bytes in the focused document's text budget, without
//! a per-character index or temporary storage.

const std = @import("std");
const assert = std.debug.assert;

pub const Range = struct {
    start: u32,
    end: u32,

    pub fn ordered(first: u32, second: u32) Range {
        return .{ .start = @min(first, second), .end = @max(first, second) };
    }
};

pub fn toUnits(text: []const u8, byte_index: u32) u32 {
    assert(byte_index <= text.len);
    assert(isBoundary(text, byte_index));
    var units: u32 = 0;
    var byte: u32 = 0;
    while (byte < byte_index) {
        const size = scalarBytes(text[byte]);
        assert(size <= byte_index - byte);
        units += if (size == 4) @as(u32, 2) else 1;
        byte += size;
    }
    return units;
}

pub fn toBytes(text: []const u8, range: Range) ?Range {
    assert(range.start <= range.end);
    assert(text.len <= std.math.maxInt(u32));
    // An insertion inside a surrogate pair snaps before it; an extended edit expands
    // to include both halves. The engine never receives an offset into a UTF-8 sequence.
    const start = seek(text, range.start, false) orelse return null;
    const end = if (range.start == range.end) start else seek(text, range.end, true) orelse
        return null;
    assert(start <= end);
    return .{ .start = start, .end = end };
}

pub fn isBoundary(text: []const u8, byte_index: u32) bool {
    if (byte_index > text.len) return false;
    return byte_index == text.len or text[byte_index] & 0xc0 != 0x80;
}

fn seek(text: []const u8, target: u32, forward: bool) ?u32 {
    var units: u32 = 0;
    var byte: u32 = 0;
    while (byte < text.len) {
        if (units == target) return byte;
        const size = scalarBytes(text[byte]);
        assert(size <= text.len - byte);
        if (size == 4) {
            if (units + 1 == target) return if (forward) byte + size else byte;
            units += 2;
        } else {
            units += 1;
        }
        byte += size;
    }
    return if (units == target) byte else null;
}

fn scalarBytes(leading_byte: u8) u32 {
    // Both clipboard and editor snapshots contain valid UTF-8. Walking from byte zero
    // and advancing by each whole scalar guarantees this byte is a lead byte.
    assert(leading_byte & 0xc0 != 0x80);
    return std.unicode.utf8ByteSequenceLength(leading_byte) catch unreachable;
}

test "document positions include both empty document and final insertion point" {
    const expect = std.testing.expectEqual;
    try expect(@as(?Range, .{ .start = 0, .end = 0 }), toBytes("", .ordered(0, 0)));
    try expect(null, toBytes("", .ordered(0, 1)));
    try expect(@as(u32, 3), toUnits("abc", 3));
    try expect(@as(?Range, .{ .start = 3, .end = 3 }), toBytes("abc", .ordered(3, 3)));
    try expect(null, toBytes("abc", .ordered(4, 4)));
}

test "a UTF-16 edit spanning part of an emoji preserves the UTF-8 boundary" {
    const expect = std.testing.expectEqual;
    const text = "é🍊東z";
    try expect(@as(u32, 3), toUnits(text, 6));
    try expect(@as(u32, 5), toUnits(text, text.len));
    try expect(@as(?Range, .{ .start = 2, .end = 2 }), toBytes(text, .ordered(2, 2)));
    try expect(@as(?Range, .{ .start = 2, .end = 6 }), toBytes(text, .ordered(1, 2)));
    try expect(@as(?Range, .{ .start = 2, .end = 9 }), toBytes(text, .ordered(2, 4)));
    try expect(null, toBytes(text, .ordered(4, 6)));
}
