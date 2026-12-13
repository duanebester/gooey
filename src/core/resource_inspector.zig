const std = @import("std");
const debugger = @import("debugger.zig");
const Window = @import("window.zig").Window;
const ResourceLimits = @import("limits.zig").ResourceLimits;
const KeyCode = @import("../input/mod.zig").KeyCode;
const assert = std.debug.assert;

// All pages share the existing overlay reservation. The field names also drive the
// limit lookup and validation, so the displayed override always names the tested field.
pub const page_size = 6;
pub const starts = [_]u8{ 0, 6, 11, fields.len };
pub const page_count: u8 = starts.len - 1;
pub const fields = [_]Field{
    .{ .label = "Elements", .path = "build.element_count_frame_max" },
    .{ .label = "Text bytes", .path = "build.text_bytes_frame_max" },
    .{ .label = "Glyphs", .path = "paint.glyph_count_frame_max" },
    .{ .label = "Quads", .path = "paint.quad_count_frame_max" },
    .{ .label = "Paint records", .path = "records.paint_record_count_frame_max" },
    .{ .label = "Hit records", .path = "records.hit_record_count_frame_max" },
    .{ .label = "Retained 64 B", .path = "retained.slot_count_64" },
    .{ .label = "Retained 256 B", .path = "retained.slot_count_256" },
    .{ .label = "Retained 1 KiB", .path = "retained.slot_count_1024" },
    .{ .label = "Retained 4 KiB", .path = "retained.slot_count_4096" },
    .{ .label = "Entities/type", .path = "entities.count_per_type_max" },
    .{ .label = "Events", .path = "events.queue_count_max" },
    .{ .label = "Event text (B)", .path = "events.text_bytes_max" },
    .{ .label = "Completions", .path = "events.completion_count_max", .power_of_two = true },
};

const Field = struct {
    label: []const u8,
    path: []const u8,
    power_of_two: bool = false,

    fn value(comptime self: Field, limits: anytype) @TypeOf(&limits.build.text_bytes_frame_max) {
        const dot = comptime std.mem.indexOfScalar(u8, self.path, '.').?;
        return &@field(@field(limits, self.path[0..dot]), self.path[dot + 1 ..]);
    }
};

pub const Sample = struct {
    current: u32 = 0,
    peak: u32 = 0,

    pub fn record(self: *Sample, count: u32) void {
        self.current = count;
        self.peak = @max(self.peak, count);
    }
};

// Six counters per flip, three per drain, no paint scan. Only the open panel reads the
// four slabs and at most entity_pool_count_max pool headers. Never walk individual slots.
pub const Usage = struct {
    frame: [page_size]Sample = @splat(.{}),
    queues: [3]Sample = @splat(.{}),
    page_index: u8 = 0,
    row: u8 = 0,

    pub fn measured(self: *Usage, text_bytes: u32) void {
        const text = &self.frame[1];
        text.peak = @max(text.peak, text_bytes);
    }

    pub fn presented(self: *Usage, window: *const Window) void {
        const frame = window.rendered();
        const packed_frame = &window.packed_frame;
        assert(frame.frame_number == packed_frame.frame_number);
        assert(window.node_count > 0);
        const counts = [page_size]u32{
            window.node_count - 1, // The window root has a separate slot.
            frame.text_len,
            packed_frame.app_counts.glyphs,
            packed_frame.app_counts.quads,
            debugger.appPaintCount(frame),
            frame.hit_count,
        };
        for (&self.frame, counts) |*sample, count| sample.record(count);
    }

    pub fn page(self: *const Usage, window: *const Window) [page_size]Sample {
        assert(self.page_index < page_count);
        if (self.page_index == 0) return self.frame;
        var live: [page_size]Sample = @splat(.{});
        if (self.page_index == 2) {
            live[0..self.queues.len].* = self.queues;
            return live;
        }
        for (&window.retained.slabs, 0..) |*slab, index| {
            live[index] = .{ .current = slab.liveCount(), .peak = slab.peak };
        }
        // The limit applies independently to each entity type, not to their sum.
        var entities: Sample = .{};
        const store = window.store;
        assert(store.pool_count <= @import("handler.zig").entity_pool_count_max);
        for (store.pools[0..store.pool_count]) |*entry| {
            const pool = entry.app_pool orelse continue;
            entities.current = @max(entities.current, pool.capacity() - pool.free_count);
            entities.peak = @max(entities.peak, pool.peak);
        }
        live[4] = entities;
        return live;
    }

    pub fn rows(self: *const Usage) u8 {
        assert(self.page_index < page_count);
        return starts[self.page_index + 1] - starts[self.page_index];
    }

    pub fn move(self: *Usage, key: KeyCode) void {
        const count = self.rows();
        assert(self.row < count);
        switch (key) {
            .up => self.row = (self.row + count - 1) % count,
            .down => self.row = (self.row + 1) % count,
            .left => self.page_index = (self.page_index + page_count - 1) % page_count,
            .right => self.page_index = (self.page_index + 1) % page_count,
            else => unreachable,
        }
        self.row = @min(self.row, self.rows() - 1);
        assert(self.row < self.rows());
    }
};

pub fn capacity(limits: *const ResourceLimits, index: u8) u32 {
    assert(index < fields.len);
    inline for (fields, 0..) |field, i| {
        if (i == index) {
            const declared = field.value(limits).*;
            // CompletionRing uses a mask and rounds its reservation up at startup.
            if (field.power_of_two) return std.math.ceilPowerOfTwoAssert(u32, declared);
            return declared;
        }
    }
    unreachable;
}

/// Try one override with 25% spare above the observed peak. Avoid drastic cuts after
/// a short session and never suggest changing a second interdependent field silently.
pub fn suggestion(limits: *const ResourceLimits, index: u8, sample: Sample) ?u32 {
    const limit = capacity(limits, index);
    assert(sample.current <= sample.peak);
    assert(sample.peak <= limit);
    if (sample.peak == 0) return null;
    const minimum = @divFloor(limit + 1, 2);
    var proposed = @max(minimum, sample.peak + @divFloor(sample.peak + 3, 4));
    if (fields[index].power_of_two) proposed = std.math.ceilPowerOfTwoAssert(u32, proposed);
    if (proposed == limit) return null;
    var trial = limits.*;
    inline for (fields, 0..) |field, i| {
        if (i == index) field.value(&trial).* = proposed;
    }
    if (trial.check() != null) return null;
    if (debugger.withHeadroom(&trial).check() != null) return null;
    return proposed;
}

comptime {
    for (0..page_count) |i| {
        assert(starts[i] < starts[i + 1]);
        assert(starts[i + 1] - starts[i] <= page_size);
    }
    assert(@sizeOf(Usage) <= 80);
}

test "suggestions respect observed peaks, input burst minimum and ring rounding" {
    const testing = std.testing;
    var limits = ResourceLimits.small;
    try testing.expectEqual(null, suggestion(&limits, 0, .{}));
    try testing.expectEqual(1024, suggestion(&limits, 0, .{ .peak = 21 }).?);
    const exact = comptime ResourceLimits.small.with_demand(.{ .elements = 1024 });
    const combined = exact.with_demand(.{ .elements = 1 });
    try testing.expectEqual(1024, suggestion(&exact, 0, .{ .peak = 21 }).?);
    try testing.expectEqual(null, suggestion(&combined, 0, .{ .peak = 21 }));
    try testing.expectEqual(capacity(&limits, 0), capacity(&combined, 0));
    try testing.expectEqual(80, suggestion(&limits, 10, .{ .peak = 64 }).?);
    limits.entities.count_per_type_max = 65;
    try testing.expectEqual(33, suggestion(&limits, 10, .{ .peak = 1 }).?);
    try testing.expectEqual(null, suggestion(&limits, 11, .{ .peak = 1 }));
    limits.events.completion_count_max = 33;
    try testing.expectEqual(64, capacity(&limits, 13));
    try testing.expectEqual(32, suggestion(&limits, 13, .{ .peak = 1 }).?);
    try testing.expectEqual(33, limits.events.completion_count_max);
    // Above 80% peak, Try suggests raising by 25% unless that breaks a ceiling or relationship.
    limits = ResourceLimits.small;
    limits.entities.count_per_type_max = 100;
    try testing.expectEqual(113, suggestion(&limits, 10, .{ .peak = 90 }).?);
    const ceiling = ResourceLimits.ceiling;
    try testing.expectEqual(null, suggestion(&ceiling, 0, .{ .peak = capacity(&ceiling, 0) }));
}
