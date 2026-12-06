const std = @import("std");
const limits_mod = @import("limits.zig");

const assert = std.debug.assert;

pub const TextureSlot = packed struct(u16) {
    index: u8,
    generation: u8,
};

pub const Demand = enum(u8) {
    idle,
    streaming,
    once,
};

pub const once_tick_max: u32 = 240;

pub const Handoff = usize;
pub const handoff_none: Handoff = 0;

pub const Error = error{TextureSlotsExhausted};

pub const TextureSlots = struct {
    slots: [limits_mod.MAX_TEXTURE_SLOTS]Slot,
    count_max: u8,
    width_max: u32,
    height_max: u32,
    pulling: std.atomic.Value(bool),

    const Slot = struct {
        claimed: bool,
        generation: u8,
        content_width: u32,
        content_height: u32,
        demand: std.atomic.Value(Demand),
        handoff: std.atomic.Value(Handoff),
        once_ticks: u32,
    };

    pub fn init(self: *TextureSlots, limits: *const limits_mod.TextureLimits) void {
        assert(limits.check() == null);
        assert(limits.slot_count_max <= self.slots.len);
        self.count_max = @intCast(limits.slot_count_max);
        self.width_max = limits.frame_width_max;
        self.height_max = limits.frame_height_max;
        self.pulling = .init(false);
        for (&self.slots) |*slot| {
            slot.claimed = false;
            slot.generation = 0;
            slot.content_width = 0;
            slot.content_height = 0;
            slot.demand = .init(.idle);
            slot.handoff = .init(handoff_none);
            slot.once_ticks = 0;
        }
        assert(self.claimedCount() == 0);
    }

    pub fn claim(self: *TextureSlots) TextureSlot {
        return self.claimChecked() catch std.debug.panic("texture pool 'slots' exhausted: " ++
            "capacity {d}, {d} in use, 1 requested. Raise " ++
            "ResourceLimits.textures.slot_count_max.", .{ self.count_max, self.count_max });
    }

    pub fn claimChecked(self: *TextureSlots) Error!TextureSlot {
        assert(self.count_max <= self.slots.len);
        for (self.slots[0..self.count_max], 0..) |*slot, index| {
            if (slot.claimed) continue;
            assert(slot.handoff.load(.acquire) == handoff_none);
            assert(slot.demand.load(.acquire) == .idle);
            slot.claimed = true;
            slot.content_width = 0;
            slot.content_height = 0;
            return .{ .index = @intCast(index), .generation = slot.generation };
        }
        assert(self.claimedCount() == self.count_max);
        return error.TextureSlotsExhausted;
    }

    pub fn release(self: *TextureSlots, texture: TextureSlot) void {
        const slot = self.slotOf(texture);
        assert(slot.handoff.load(.acquire) == handoff_none);
        slot.demand.store(.idle, .release);
        slot.claimed = false;
        slot.generation +%= 1;
        slot.content_width = 0;
        slot.content_height = 0;
        assert(!slot.claimed);
    }

    pub fn setContentSize(self: *TextureSlots, texture: TextureSlot, width: u32, height: u32) void {
        assert(width <= self.width_max);
        assert(height <= self.height_max);
        const slot = self.slotOf(texture);
        slot.content_width = width;
        slot.content_height = height;
    }

    pub fn contentSize(self: *TextureSlots, texture: TextureSlot) ?[2]u32 {
        const slot = self.slotOf(texture);
        if (slot.content_width == 0) return null;
        assert(slot.content_height > 0);
        return .{ slot.content_width, slot.content_height };
    }

    pub fn publish(self: *TextureSlots, texture: TextureSlot, handoff: Handoff) void {
        assert(handoff != handoff_none);
        const slot = self.slotOf(texture);
        assert(slot.handoff.load(.acquire) == handoff_none);
        slot.handoff.store(handoff, .release);
    }

    pub fn withdraw(self: *TextureSlots, texture: TextureSlot) void {
        const slot = self.slotOf(texture);
        slot.demand.store(.idle, .release);
        slot.handoff.store(handoff_none, .seq_cst);
        while (self.pulling.load(.seq_cst)) std.atomic.spinLoopHint();
        assert(slot.handoff.load(.acquire) == handoff_none);
    }

    pub fn beginPull(self: *TextureSlots) void {
        assert(!self.pulling.load(.monotonic));
        self.pulling.store(true, .seq_cst);
    }

    pub fn endPull(self: *TextureSlots) void {
        assert(self.pulling.load(.monotonic));
        self.pulling.store(false, .release);
    }

    pub fn setDemand(self: *TextureSlots, texture: TextureSlot, demand: Demand) void {
        const slot = self.slotOf(texture);
        if (demand != .idle) assert(slot.handoff.load(.acquire) != handoff_none);
        slot.demand.store(demand, .release);
    }

    pub fn demanded(self: *const TextureSlots) bool {
        assert(self.count_max <= self.slots.len);
        for (self.slots[0..self.count_max]) |*slot| {
            if (slot.demand.load(.acquire) != .idle) return true;
        }
        return false;
    }

    pub fn handoffAt(self: *const TextureSlots, index: u8) Handoff {
        assert(index < self.count_max);
        return self.slots[index].handoff.load(.acquire);
    }

    pub fn demandAt(self: *const TextureSlots, index: u8) Demand {
        assert(index < self.count_max);
        return self.slots[index].demand.load(.acquire);
    }

    pub fn tickOnce(self: *TextureSlots, index: u8, frame_shown: bool) bool {
        assert(index < self.count_max);
        const slot = &self.slots[index];
        if (slot.demand.load(.acquire) != .once) {
            slot.once_ticks = 0;
            return false;
        }
        slot.once_ticks += 1;
        assert(slot.once_ticks <= once_tick_max);
        if (!frame_shown and slot.once_ticks < once_tick_max) return false;
        slot.once_ticks = 0;
        return slot.demand.cmpxchgStrong(.once, .idle, .acq_rel, .acquire) == null;
    }

    pub fn check(self: *const TextureSlots, texture: TextureSlot) void {
        assert(texture.index < self.count_max);
        const slot = &self.slots[texture.index];
        if (!slot.claimed or slot.generation != texture.generation) {
            std.debug.panic("texture slot {d} generation {d} used after release " ++
                "(slot is {s}, generation {d}).", .{
                texture.index,
                texture.generation,
                if (slot.claimed) "claimed again" else "free",
                slot.generation,
            });
        }
    }

    fn slotOf(self: *TextureSlots, texture: TextureSlot) *Slot {
        self.check(texture);
        return &self.slots[texture.index];
    }

    fn claimedCount(self: *const TextureSlots) u32 {
        var count: u32 = 0;
        for (self.slots[0..self.count_max]) |*slot| count += @intFromBool(slot.claimed);
        assert(count <= self.count_max);
        return count;
    }
};

test "texture slots fill exactly, refuse one more, and reuse a released slot" {
    var slots: TextureSlots = undefined;
    var limits = limits_mod.TextureLimits.video_1080p;
    limits.slot_count_max = 3;
    limits.draw_count_frame_max = 3;
    slots.init(&limits);
    var claimed: [3]TextureSlot = undefined;
    for (&claimed, 0..) |*texture, index| {
        texture.* = try slots.claimChecked();
        try std.testing.expectEqual(@as(u8, @intCast(index)), texture.index);
    }
    try std.testing.expectEqual(@as(u32, 3), slots.claimedCount());
    try std.testing.expectError(error.TextureSlotsExhausted, slots.claimChecked());
    slots.release(claimed[1]);
    const again = try slots.claimChecked();
    try std.testing.expectEqual(@as(u8, 1), again.index);
    try std.testing.expectEqual(@as(u8, 1), again.generation);
    try std.testing.expectError(error.TextureSlotsExhausted, slots.claimChecked());
}

test "a profile without texture slots has none to claim" {
    var slots: TextureSlots = undefined;
    slots.init(&limits_mod.TextureLimits.none);
    try std.testing.expectError(error.TextureSlotsExhausted, slots.claimChecked());
    try std.testing.expect(!slots.demanded());
}

test "content size starts unknown and resets when the slot is released" {
    var slots: TextureSlots = undefined;
    slots.init(&limits_mod.TextureLimits.video_1080p);
    const texture = slots.claim();
    try std.testing.expect(slots.contentSize(texture) == null);
    slots.setContentSize(texture, 1920, 1080);
    try std.testing.expectEqual([2]u32{ 1920, 1080 }, slots.contentSize(texture).?);
    slots.release(texture);
    const next = slots.claim();
    try std.testing.expect(slots.contentSize(next) == null);
}

test "demand keeps the link running and a once demand ends after a frame or a timeout" {
    var slots: TextureSlots = undefined;
    var limits = limits_mod.TextureLimits.video_1080p;
    limits.slot_count_max = 2;
    slots.init(&limits);
    const first = slots.claim();
    const second = slots.claim();
    slots.publish(first, 0x1000);
    slots.publish(second, 0x2000);
    try std.testing.expect(!slots.demanded());
    slots.setDemand(first, .once);
    try std.testing.expect(slots.demanded());
    try std.testing.expect(!slots.tickOnce(first.index, false));
    try std.testing.expect(slots.tickOnce(first.index, true));
    try std.testing.expectEqual(Demand.idle, slots.demandAt(first.index));
    try std.testing.expect(!slots.demanded());
    slots.setDemand(second, .once);
    var tick: u32 = 1;
    while (tick < once_tick_max) : (tick += 1) {
        try std.testing.expect(!slots.tickOnce(second.index, false));
    }
    try std.testing.expect(slots.tickOnce(second.index, false));
    try std.testing.expect(!slots.demanded());
    slots.setDemand(second, .streaming);
    try std.testing.expect(!slots.tickOnce(second.index, true));
    try std.testing.expectEqual(Demand.streaming, slots.demandAt(second.index));
    slots.withdraw(second);
    try std.testing.expectEqual(handoff_none, slots.handoffAt(second.index));
    try std.testing.expect(!slots.demanded());
}
