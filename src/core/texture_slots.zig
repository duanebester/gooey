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

pub const DemandState = packed struct(u32) {
    demand: Demand,
    once_serial: u24,
};

pub const once_tick_max: u32 = 240;

pub const Handoff = usize;
pub const handoff_none: Handoff = 0;

pub const Error = error{TextureSlotsExhausted};

const withdraw_spin_count_max: u32 = 1 << 30;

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
        quarter_turns: u2,
        demand: std.atomic.Value(DemandState),
        handoff: std.atomic.Value(Handoff),
        publish_count: std.atomic.Value(u32),
        once_ticks: u32,
        once_serial_pulled: u24,
        once_serial_ticked: u24,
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
            slot.quarter_turns = 0;
            slot.demand = .init(.{ .demand = .idle, .once_serial = 0 });
            slot.handoff = .init(handoff_none);
            slot.publish_count = .init(0);
            slot.once_ticks = 0;
            slot.once_serial_pulled = 0;
            slot.once_serial_ticked = 0;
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
            assert(slot.demand.load(.acquire).demand == .idle);
            slot.claimed = true;
            slot.content_width = 0;
            slot.content_height = 0;
            slot.quarter_turns = 0;
            return .{ .index = @intCast(index), .generation = slot.generation };
        }
        assert(self.claimedCount() == self.count_max);
        return error.TextureSlotsExhausted;
    }

    pub fn release(self: *TextureSlots, texture: TextureSlot) void {
        const slot = self.slotOf(texture);
        assert(slot.handoff.load(.acquire) == handoff_none);
        storeDemand(slot, .idle);
        slot.claimed = false;
        slot.generation +%= 1;
        slot.content_width = 0;
        slot.content_height = 0;
        slot.quarter_turns = 0;
        assert(!slot.claimed);
    }

    pub fn setContentSize(
        self: *TextureSlots,
        texture: TextureSlot,
        width: u32,
        height: u32,
        quarter_turns: u2,
    ) void {
        const odd = quarter_turns & 1 == 1;
        assert((if (odd) height else width) <= self.width_max);
        assert((if (odd) width else height) <= self.height_max);
        const slot = self.slotOf(texture);
        slot.content_width = width;
        slot.content_height = height;
        slot.quarter_turns = quarter_turns;
    }

    pub fn quarterTurns(self: *TextureSlots, texture: TextureSlot) u2 {
        const slot = self.slotOf(texture);
        if (slot.quarter_turns != 0) assert(slot.content_width > 0);
        return slot.quarter_turns;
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
        _ = slot.publish_count.fetchAdd(1, .monotonic);
        slot.handoff.store(handoff, .seq_cst);
        assert(slot.handoff.load(.monotonic) == handoff);
    }

    pub fn withdraw(self: *TextureSlots, texture: TextureSlot) void {
        const slot = self.slotOf(texture);
        storeDemand(slot, .idle);
        slot.handoff.store(handoff_none, .seq_cst);
        var spin_count: u32 = 0;
        while (self.pulling.load(.seq_cst)) : (spin_count += 1) {
            if (spin_count == withdraw_spin_count_max) {
                std.debug.panic("texture slot {d} withdraw waited {d} spins for the " ++
                    "render thread's pull to end.", .{ texture.index, spin_count });
            }
            std.atomic.spinLoopHint();
        }
        assert(slot.handoff.load(.acquire) == handoff_none);
    }

    pub fn beginPull(self: *TextureSlots) void {
        assert(!self.pulling.load(.monotonic));
        self.pulling.store(true, .seq_cst);
        for (self.slots[0..self.count_max]) |*slot| {
            slot.once_serial_pulled = slot.demand.load(.seq_cst).once_serial;
        }
        assert(self.pulling.load(.monotonic));
    }

    pub fn endPull(self: *TextureSlots) void {
        assert(self.pulling.load(.monotonic));
        self.pulling.store(false, .release);
    }

    pub fn setDemand(self: *TextureSlots, texture: TextureSlot, demand: Demand) void {
        const slot = self.slotOf(texture);
        if (demand != .idle) assert(slot.handoff.load(.acquire) != handoff_none);
        storeDemand(slot, demand);
    }

    pub fn demanded(self: *const TextureSlots) bool {
        assert(self.count_max <= self.slots.len);
        for (self.slots[0..self.count_max]) |*slot| {
            if (slot.demand.load(.acquire).demand != .idle) return true;
        }
        return false;
    }

    pub fn handoffAt(self: *const TextureSlots, index: u8) Handoff {
        assert(index < self.count_max);
        return self.slots[index].handoff.load(.seq_cst);
    }

    pub fn publishCountAt(self: *const TextureSlots, index: u8) u32 {
        assert(index < self.count_max);
        return self.slots[index].publish_count.load(.monotonic);
    }

    pub fn demandAt(self: *const TextureSlots, index: u8) Demand {
        assert(index < self.count_max);
        return self.slots[index].demand.load(.acquire).demand;
    }

    pub fn tickOnce(self: *TextureSlots, index: u8, frame_shown: bool) bool {
        assert(index < self.count_max);
        const slot = &self.slots[index];
        const state = slot.demand.load(.acquire);
        if (state.demand != .once) {
            slot.once_ticks = 0;
            return false;
        }
        if (state.once_serial != slot.once_serial_ticked) {
            slot.once_serial_ticked = state.once_serial;
            slot.once_ticks = 0;
        }
        slot.once_ticks += 1;
        assert(slot.once_ticks <= once_tick_max);
        const shown = frame_shown and state.once_serial == slot.once_serial_pulled;
        if (!shown and slot.once_ticks < once_tick_max) return false;
        slot.once_ticks = 0;
        const ended: DemandState = .{ .demand = .idle, .once_serial = state.once_serial };
        return slot.demand.cmpxchgStrong(state, ended, .acq_rel, .acquire) == null;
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

    fn storeDemand(slot: *Slot, demand: Demand) void {
        const previous = slot.demand.load(.acquire);
        const serial = previous.once_serial +% @intFromBool(demand == .once);
        slot.demand.store(.{ .demand = demand, .once_serial = serial }, .seq_cst);
        assert(slot.demand.load(.monotonic).demand == demand);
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
    slots.setContentSize(texture, 1920, 1080, 0);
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
    slots.beginPull();
    slots.endPull();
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

test "a frame pulled before a newer once demand does not end it" {
    var slots: TextureSlots = undefined;
    slots.init(&limits_mod.TextureLimits.video_1080p);
    const texture = slots.claim();
    slots.publish(texture, 0x1000);
    slots.setDemand(texture, .once);
    slots.beginPull();
    slots.endPull();
    slots.setDemand(texture, .once);
    try std.testing.expect(!slots.tickOnce(texture.index, true));
    try std.testing.expectEqual(Demand.once, slots.demandAt(texture.index));
    slots.beginPull();
    slots.endPull();
    try std.testing.expect(slots.tickOnce(texture.index, true));
    try std.testing.expect(!slots.demanded());
}

test "each publish counts so a reused slot can drop the previous owner's frame" {
    var slots: TextureSlots = undefined;
    slots.init(&limits_mod.TextureLimits.video_1080p);
    const first = slots.claim();
    slots.publish(first, 0x1000);
    const first_count = slots.publishCountAt(first.index);
    slots.withdraw(first);
    slots.release(first);
    const second = slots.claim();
    try std.testing.expectEqual(first.index, second.index);
    slots.publish(second, 0x1000);
    try std.testing.expect(slots.publishCountAt(second.index) != first_count);
}
