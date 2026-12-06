//! A window's texture slots: which are claimed, what size their content is, whether the
//! display must keep running for them, and the handoff that tells the render thread
//! where a slot's frames come from.
//!
//! Threads. The main thread claims, releases, sizes, publishes, and sets demand. The
//! render thread reads the handoff and demand, and is the only thread that ends a `once`
//! demand. Each per-slot field the render thread reads is atomic, so no lock is held on
//! the draw path.
//!
//! Resource sketch: at most `MAX_TEXTURE_SLOTS` (16) slots, stored inline (16 x 32 B).
//! Nothing is allocated; `ResourceLimits.textures.slot_count_max` limits how many slots
//! a window may claim.

const std = @import("std");
const limits_mod = @import("limits.zig");

const assert = std.debug.assert;

/// A claimed slot. The generation catches a slot drawn or fed after it was released.
pub const TextureSlot = packed struct(u16) {
    index: u8,
    generation: u8,
};

/// Why the display link must run for a slot.
pub const Demand = enum(u8) {
    /// Nothing new will arrive: a paused video, or no producer.
    idle,
    /// New frames keep arriving: a playing video.
    streaming,
    /// One new frame is due, after an open or a seek while paused. The render thread
    /// returns the slot to `idle` once it shows that frame or after `once_tick_max` ticks.
    once,
};

/// Display ticks a `once` demand keeps the link running without a new frame (two seconds
/// at 120 Hz). A seek that never delivers a frame then parks instead of spinning.
pub const once_tick_max: u32 = 240;

/// Where a slot's frames come from, interpreted only by the platform renderer: on Apple
/// platforms, a retained `AVPlayerItemVideoOutput`.
pub const Handoff = usize;
pub const handoff_none: Handoff = 0;

pub const Error = error{TextureSlotsExhausted};

pub const TextureSlots = struct {
    slots: [limits_mod.MAX_TEXTURE_SLOTS]Slot,
    count_max: u8,
    width_max: u32,
    height_max: u32,
    /// Set by the render thread while it pulls frames through handoffs, so `withdraw`
    /// can wait until no pull still uses a handoff it is taking away.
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

    /// Claims a free slot. Exhaustion is a capacity-planning error, so it panics.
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

    /// Frees a slot. Its producer must already have withdrawn, so the render thread no
    /// longer pulls from it; frames still in flight keep their own references.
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

    /// Records the producer's frame size, which `Painter.texture` fits into its bounds.
    pub fn setContentSize(self: *TextureSlots, texture: TextureSlot, width: u32, height: u32) void {
        assert(width <= self.width_max);
        assert(height <= self.height_max);
        const slot = self.slotOf(texture);
        slot.content_width = width;
        slot.content_height = height;
    }

    /// The content size, or null before the producer reported one.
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

    /// Stops the render thread pulling from the slot's producer. Returns once no pull
    /// still uses the old handoff, so the caller may then free the producer. The wait is
    /// bounded by one pull (one frame copy per slot), and frames already pulled keep
    /// their own references.
    pub fn withdraw(self: *TextureSlots, texture: TextureSlot) void {
        const slot = self.slotOf(texture);
        slot.demand.store(.idle, .release);
        slot.handoff.store(handoff_none, .seq_cst);
        while (self.pulling.load(.seq_cst)) std.atomic.spinLoopHint();
        assert(slot.handoff.load(.acquire) == handoff_none);
    }

    /// Render thread: brackets every read of handoffs that may be withdrawn.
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

    /// Whether any slot needs the display link running. Main thread, for pacing.
    pub fn demanded(self: *const TextureSlots) bool {
        assert(self.count_max <= self.slots.len);
        for (self.slots[0..self.count_max]) |*slot| {
            if (slot.demand.load(.acquire) != .idle) return true;
        }
        return false;
    }

    /// Render thread: the producer of slot `index`, or none.
    pub fn handoffAt(self: *const TextureSlots, index: u8) Handoff {
        assert(index < self.count_max);
        return self.slots[index].handoff.load(.acquire);
    }

    pub fn demandAt(self: *const TextureSlots, index: u8) Demand {
        assert(index < self.count_max);
        return self.slots[index].demand.load(.acquire);
    }

    /// Render thread, once per display tick for a slot with `once` demand. Returns true
    /// when the demand ended, so the caller wakes the main thread to park the link.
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
        // The main thread may have moved the slot on (to streaming, say) meanwhile; only
        // the `once` it asked for ends here.
        return slot.demand.cmpxchgStrong(.once, .idle, .acq_rel, .acquire) == null;
    }

    /// Asserts `texture` names a claimed slot of its current generation. A stale handle is
    /// a programmer error: the slot was released and may already show other content.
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
    // Without a frame the demand lasts exactly once_tick_max ticks.
    slots.setDemand(second, .once);
    var tick: u32 = 1;
    while (tick < once_tick_max) : (tick += 1) {
        try std.testing.expect(!slots.tickOnce(second.index, false));
    }
    try std.testing.expect(slots.tickOnce(second.index, false));
    try std.testing.expect(!slots.demanded());
    // Streaming is not ended by ticks.
    slots.setDemand(second, .streaming);
    try std.testing.expect(!slots.tickOnce(second.index, true));
    try std.testing.expectEqual(Demand.streaming, slots.demandAt(second.index));
    slots.withdraw(second);
    try std.testing.expectEqual(handoff_none, slots.handoffAt(second.index));
    try std.testing.expect(!slots.demanded());
}
