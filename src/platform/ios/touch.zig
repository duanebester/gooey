//! Maps UIKit's touches to the stable `i32` ids core's `TouchEvent` carries.
//!
//! UIKit identifies a finger by its `UITouch` object, which stays the same from
//! `touchesBegan` to `touchesEnded`; core identifies it by an `i32`. The table pairs each
//! live touch's address with an id from a counter, so an id is never reused while core
//! could still hold the touch it named.
//!
//! Resource sketch: `touch_count_ceiling` (16) slots of 16 bytes, inside the host, so no
//! allocation. The app's `ResourceLimits.events.touch_count_max` bounds the slots in use;
//! one more finger is a capacity error, as in core's tracker. Every operation scans at
//! most `touch_count_max` slots.

const std = @import("std");
const limits_mod = @import("../../core/limits.zig");

const assert = std.debug.assert;

const slot_count = limits_mod.touch_count_ceiling;

pub const TouchTable = struct {
    keys: [slot_count]usize,
    ids: [slot_count]i32,
    count: u32,
    count_max: u32,
    id_next: i32,

    pub fn init(count_max: u32) TouchTable {
        assert(count_max >= limits_mod.touch_count_gesture_min);
        assert(count_max <= slot_count);
        return .{
            .keys = @splat(0),
            .ids = @splat(0),
            .count = 0,
            .count_max = count_max,
            .id_next = 0,
        };
    }

    /// Gives a new finger, identified by `key` (its `UITouch` address), the next id. A
    /// finger past `count_max` stops the app, naming the pool, as core's tracker does.
    pub fn claim(self: *TouchTable, key: usize, frame_number: u64) i32 {
        assert(key != 0);
        assert(self.find(key) == null);
        assert(self.count <= self.count_max);
        if (self.count == self.count_max) {
            std.debug.panic("touch pool 'ResourceLimits.events.touch_count_max' exhausted: " ++
                "capacity {d}, {d} in use, 1 requested (iOS touch table, frame {d})", .{
                self.count_max,
                self.count,
                frame_number,
            });
        }
        const id = self.id_next;
        // Wrapping stays non-negative: 2^31 touches pass before an id repeats.
        self.id_next = if (id == std.math.maxInt(i32)) 0 else id + 1;
        self.keys[self.count] = key;
        self.ids[self.count] = id;
        self.count += 1;
        assert(self.find(key).? == id);
        return id;
    }

    pub fn find(self: *const TouchTable, key: usize) ?i32 {
        assert(self.count <= self.count_max);
        for (self.keys[0..self.count], self.ids[0..self.count]) |held, id| {
            if (held == key) return id;
        }
        return null;
    }

    /// Ends a finger's touch; null for a touch the table never claimed, such as one that
    /// went down before the host bound the view.
    pub fn release(self: *TouchTable, key: usize) ?i32 {
        assert(key != 0);
        for (self.keys[0..self.count], 0..) |held, index| {
            if (held != key) continue;
            const id = self.ids[index];
            const last = self.count - 1;
            self.keys[index] = self.keys[last];
            self.ids[index] = self.ids[last];
            self.keys[last] = 0;
            self.ids[last] = 0;
            self.count = last;
            assert(self.find(key) == null);
            return id;
        }
        return null;
    }

    pub fn clear(self: *TouchTable) void {
        @memset(self.keys[0..self.count], 0);
        @memset(self.ids[0..self.count], 0);
        self.count = 0;
        assert(self.find(1) == null);
    }
};

// Goal: ids stay stable per touch, are never reused while touches are live, a released
// slot is reused for a new touch, and an unknown key releases to null. Asymmetric order
// (release the first of three) catches a swap-remove that drops the wrong entry.
test "TouchTable keeps ids stable, unique, and reuses released slots" {
    var table = TouchTable.init(3);
    const a = table.claim(0x1000, 1);
    const b = table.claim(0x2000, 1);
    const c = table.claim(0x3000, 1);
    try std.testing.expectEqual(@as(i32, 0), a);
    try std.testing.expectEqual(@as(i32, 1), b);
    try std.testing.expectEqual(@as(i32, 2), c);
    try std.testing.expectEqual(@as(?i32, a), table.release(0x1000));
    try std.testing.expectEqual(@as(?i32, null), table.release(0x1000));
    try std.testing.expectEqual(@as(?i32, b), table.find(0x2000));
    try std.testing.expectEqual(@as(?i32, c), table.find(0x3000));
    // The freed slot takes a new finger with a fresh id, filling the table exactly.
    try std.testing.expectEqual(@as(i32, 3), table.claim(0x1000, 2));
    try std.testing.expectEqual(@as(u32, 3), table.count);
    table.clear();
    try std.testing.expectEqual(@as(u32, 0), table.count);
    try std.testing.expectEqual(@as(?i32, null), table.find(0x2000));
}

test "TouchTable ids wrap to zero, never negative" {
    var table = TouchTable.init(2);
    table.id_next = std.math.maxInt(i32);
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), table.claim(0x10, 1));
    try std.testing.expectEqual(@as(i32, 0), table.claim(0x20, 1));
}
